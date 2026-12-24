//! Per-instance state shared by the control (1024) and session (1025) ports: the instance
//! identity, the session cgroup manager, and the two-phase share generation fence.

use std::{
    collections::{BTreeMap, BTreeSet},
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

use super::{
    binds::{self, VerifiedBind},
    cgroup::Cgroups,
    gitconfig,
    plugins::Supervisor,
    share::open_dir,
};
use crate::protocol::{
    BASE_CAPS, ExpectedShare, REQUIRE_CGROUP_REAP, SyncBinds, invalid, is_share_name,
};

pub(crate) const SHARE_ROOT: &str = "/mnt/share";
/// Bound on waiting for a committed share to appear (or to match its expected identity).
pub(crate) const SHARE_RETRY: Duration = Duration::from_secs(2);

pub(crate) struct GuestState {
    boot_id: String,
    pub(crate) cgroups: Option<Cgroups>,
    pub(super) plugins: Arc<Supervisor>,
    fence: Arc<RwLock<Fence>>,
    share_root: PathBuf,
    git_guest_home: Option<PathBuf>,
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
    active_binds: BTreeMap<String, VerifiedBind>,
    /// Guest-visible nodes observed before the host was allowed to replace the share table.
    previous: BTreeMap<String, PreviousShare>,
}

/// A denied open is neither proof of absence nor an inode. Keep all observed
/// candidates across unconfirmed replacements until a successful commit.
#[derive(Clone, Default)]
struct PreviousShare {
    inodes: BTreeSet<u64>,
    denied: bool,
}

impl PreviousShare {
    fn observe(&mut self, inode: u64) {
        // An initially unknown baseline cannot be recovered by a later scan:
        // the host may already have replaced the share in the meantime.
        if !self.denied || !self.inodes.is_empty() {
            self.inodes.insert(inode);
        }
    }

    fn accepts(&self, share: &ExpectedShare, inode: u64) -> bool {
        let has_birth = share.expected_btime_sec.is_some() && share.expected_btime_nsec.is_some();
        if self.denied && (self.inodes.is_empty() || !share.require_new_inode || !has_birth) {
            return false;
        }
        !share.require_new_inode || !self.inodes.contains(&inode)
    }
}

impl Fence {
    /// Whether a host_path session for this share and generation may start now.
    pub(crate) fn expected_inode(&self, share: &str, generation: u64) -> Option<Option<u64>> {
        if self.active != Some(generation) {
            return None;
        }
        self.shares.get(share).copied()
    }

    pub(super) fn verified_bind(&self, share: &str, generation: u64) -> Option<&VerifiedBind> {
        self.expected_inode(share, generation)?
            .and(self.active_binds.get(share))
    }

    #[cfg(test)]
    fn admits(&self, share: &str, generation: u64) -> bool {
        self.expected_inode(share, generation).is_some()
    }
}

impl GuestState {
    pub(crate) fn new(guest_home: PathBuf) -> io::Result<Self> {
        let (cgroups, plugin_base) = Cgroups::layout();
        let mut state = Self::with(boot_id()?, cgroups, PathBuf::from(SHARE_ROOT), true);
        state.plugins = Arc::new(Supervisor::new(state.boot_id.clone(), plugin_base));
        sync_gitconfig(Some(&guest_home), &Fence::default());
        state.git_guest_home = Some(guest_home);
        Ok(state)
    }

    pub(crate) fn with(
        boot_id: String,
        cgroups: Option<Cgroups>,
        share_root: PathBuf,
        drop_caches: bool,
    ) -> Self {
        Self {
            plugins: Arc::new(Supervisor::new(boot_id.clone(), None)),
            boot_id,
            cgroups,
            fence: Arc::new(RwLock::new(Fence::default())),
            share_root,
            git_guest_home: None,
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
        if binds::available() {
            caps.push("same_path");
        }
        caps.push("clipboard_image");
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
        let mut fence = Arc::clone(&self.fence).write_owned().await;
        let committed = std::mem::take(&mut fence.shares);
        fence.active = None;
        fence.pending = None;
        fence.active_binds.clear();
        for (name, inode) in committed {
            if let Some(inode) = inode {
                fence.previous.entry(name).or_default().observe(inode);
            }
        }
        let root = self.share_root.clone();
        let guest_home = self.git_guest_home.clone();
        let pending = (tx_id.clone(), generation);
        tokio::task::spawn_blocking(move || {
            sync_gitconfig(guest_home.as_deref(), &fence);
            snapshot_inodes(&root, &mut fence.previous)?;
            fence.pending = Some(pending);
            Ok::<_, io::Error>(())
        })
        .await
        .map_err(io::Error::other)??;
        Ok(json!({
            "guestd_boot_id": self.boot_id,
            "tx_id": tx_id,
            "generation": generation,
        }))
    }

    pub(super) async fn sync_binds(&self, request: SyncBinds) -> io::Result<Value> {
        let SyncBinds {
            guestd_boot_id,
            tx_id,
            generation,
            binds,
        } = request;
        self.check_boot(&guestd_boot_id)?;
        binds::validate(&binds)?;
        let mut fence = Arc::clone(&self.fence).write_owned().await;
        if fence.active != Some(generation) {
            return Err(invalid("same-path bind generation is not committed"));
        }
        if !binds::available() {
            return Err(invalid("same-path binds require mount administration"));
        }
        // Keep the exclusive guard inside the worker even if the request disconnects.
        // A new fence_begin or an OPEN2 cannot overtake the actual mount operations.
        let root = self.share_root.clone();
        let guest_home = self.git_guest_home.clone();
        let results = tokio::task::spawn_blocking(move || {
            fence.active_binds.clear();
            let result = binds::reconcile(&root, &fence.shares, binds).map(|(results, active)| {
                fence.active_binds = active;
                results
            });
            sync_gitconfig(guest_home.as_deref(), &fence);
            result
        })
        .await
        .map_err(io::Error::other)??;
        Ok(
            json!({ "guestd_boot_id": guestd_boot_id, "tx_id": tx_id, "generation": generation, "results": results }),
        )
    }

    #[cfg(test)]
    pub(super) async fn register_bind_fixture(&self, name: &str, path: &Path) {
        self.fence
            .write()
            .await
            .active_binds
            .insert(name.into(), VerifiedBind::fixture(path));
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
        let mut fence = Arc::clone(&self.fence).write_owned().await;
        if fence.pending.as_ref() != Some(&(tx_id.clone(), generation)) {
            return Err(invalid("share fence transaction mismatch"));
        }
        fence.shares = self
            .verify_shares(expected, &fence.previous)
            .await?
            .into_iter()
            .map(|(name, ino)| (name, Some(ino)))
            .collect();
        fence.active = Some(generation);
        fence.pending = None;
        fence.previous.clear();
        let guest_home = self.git_guest_home.clone();
        tokio::task::spawn_blocking(move || sync_gitconfig(guest_home.as_deref(), &fence))
            .await
            .map_err(io::Error::other)?;
        Ok(json!({
            "guestd_boot_id": self.boot_id,
            "tx_id": tx_id,
            "generation": generation,
        }))
    }

    async fn verify_shares(
        &self,
        expected: Vec<ExpectedShare>,
        previous: &BTreeMap<String, PreviousShare>,
    ) -> io::Result<BTreeMap<String, u64>> {
        let deadline = Instant::now() + SHARE_RETRY;
        let expected = Arc::<[ExpectedShare]>::from(expected);
        let previous = Arc::new(previous.clone());
        timeout_at(deadline, async {
            if self.drop_caches {
                drop_caches().await?;
            }
            loop {
                let expected = Arc::clone(&expected);
                let previous = Arc::clone(&previous);
                let root = self.share_root.clone();
                let verified = tokio::task::spawn_blocking(move || {
                    verify_snapshot(&root, &expected, &previous)
                })
                .await
                .map_err(io::Error::other)?;
                if let Ok(verified) = verified {
                    return Ok(verified);
                }
                sleep(Duration::from_millis(25)).await;
            }
        })
        .await
        .map_err(|_| invalid("a committed share is unavailable or unverified"))?
    }

    pub(crate) fn share_root(&self) -> &Path {
        &self.share_root
    }
}

fn sync_gitconfig(guest_home: Option<&Path>, fence: &Fence) {
    let Some(guest_home) = guest_home else { return };
    let shares: BTreeSet<_> = fence.shares.keys().cloned().collect();
    let same_path_hosts = fence
        .active_binds
        .values()
        .map(|bind| bind.host_path.clone())
        .collect();
    if let Err(error) = gitconfig::sync(guest_home, &shares, &same_path_hosts) {
        eprintln!("cch-guestd: could not sync managed Git directories: {error}");
    }
}

/// Opens `<share root>/<name>` without following either link and verifies its inode when known.
pub(crate) fn open_share(
    root: &Path,
    name: &str,
    expected_inode: Option<u64>,
) -> io::Result<OwnedFd> {
    let root = open_share_root(root)?;
    let dir = open_share_dir(&root, name)?;
    let stat = directory_stat(&dir)?;
    if stat.st_dev != directory_stat(&root)?.st_dev
        || expected_inode.is_some_and(|expected| stat.st_ino != expected)
    {
        return Err(invalid("share device or inode changed"));
    }
    Ok(dir)
}

fn open_share_root(root: &Path) -> io::Result<OwnedFd> {
    let root = CString::new(root.as_os_str().as_bytes())
        .map_err(|_| invalid("share root contains NUL"))?;
    open_dir(libc::AT_FDCWD, &root)
}

fn open_share_dir(root: &OwnedFd, name: &str) -> io::Result<OwnedFd> {
    #[cfg(test)]
    tests::check_open(root, name)?;
    let name = CString::new(name).map_err(|_| invalid("share name contains NUL"))?;
    open_dir(root.as_raw_fd(), &name)
}

pub(super) fn directory_stat(dir: &OwnedFd) -> io::Result<libc::stat> {
    // SAFETY: zero is a valid initial value for this output struct.
    let mut stat: libc::stat = unsafe { std::mem::zeroed() };
    // SAFETY: dir is an open descriptor and stat is writable.
    if unsafe { libc::fstat(dir.as_raw_fd(), &mut stat) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(stat)
}

fn birth_time(dir: &OwnedFd) -> io::Result<(i64, u32)> {
    // SAFETY: zero is a valid initial value for this output struct.
    let mut stat: libc::statx = unsafe { std::mem::zeroed() };
    // SAFETY: AT_EMPTY_PATH asks statx to inspect the open directory descriptor.
    let result = unsafe {
        libc::statx(
            dir.as_raw_fd(),
            c"".as_ptr(),
            libc::AT_EMPTY_PATH,
            libc::STATX_BTIME,
            &mut stat,
        )
    };
    if result != 0 {
        return Err(io::Error::last_os_error());
    }
    if stat.stx_mask & libc::STATX_BTIME == 0 {
        return Err(invalid("share creation time is unavailable"));
    }
    Ok((stat.stx_btime.tv_sec, stat.stx_btime.tv_nsec))
}

fn snapshot_inodes(root: &Path, previous: &mut BTreeMap<String, PreviousShare>) -> io::Result<()> {
    let root = match open_share_root(root) {
        Ok(root) => root,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(error),
    };
    // Update in place: a later enumeration or stat failure must not lose a denied name.
    for entry in fs::read_dir(format!("/proc/self/fd/{}", root.as_raw_fd()))? {
        let name = entry?.file_name();
        let Some(name) = name.to_str().filter(|name| is_share_name(name)) else {
            continue;
        };
        let stat = match open_share_dir(&root, name) {
            // VirtioFS can still enumerate a moved share while denying openat.
            // Commit must verify its replacement or see ENOENT for this exact name.
            Err(error) if error.raw_os_error() == Some(libc::EPERM) => {
                previous.entry(name.into()).or_default().denied = true;
                continue;
            }
            opened => opened.and_then(|dir| directory_stat(&dir)),
        };
        match stat {
            Ok(stat) => previous
                .entry(name.into())
                .or_default()
                .observe(stat.st_ino),
            Err(error)
                if matches!(
                    error.kind(),
                    io::ErrorKind::NotFound | io::ErrorKind::NotADirectory
                ) || error.raw_os_error() == Some(libc::ELOOP) => {}
            Err(error) => return Err(error),
        }
    }
    Ok(())
}

fn verify_snapshot(
    root: &Path,
    expected: &[ExpectedShare],
    previous: &BTreeMap<String, PreviousShare>,
) -> io::Result<BTreeMap<String, u64>> {
    if expected.is_empty() && previous.is_empty() {
        return Ok(BTreeMap::new());
    }
    let root = open_share_root(root)?;
    let root_dev = directory_stat(&root)?.st_dev;
    let mut verified = BTreeMap::new();
    for share in expected {
        let dir = open_share_dir(&root, &share.share_name)?;
        let stat = directory_stat(&dir)?;
        if stat.st_dev != root_dev
            || share
                .host_ino
                .is_some_and(|expected| stat.st_ino != expected)
            || previous
                .get(&share.share_name)
                .is_some_and(|old| !old.accepts(share, stat.st_ino))
        {
            return Err(invalid("share device or inode is unverified"));
        }
        if let Some(expected) = share.expected_btime_sec.zip(share.expected_btime_nsec)
            && birth_time(&dir)? != expected
        {
            return Err(invalid("share creation time changed"));
        }
        verified.insert(share.share_name.clone(), stat.st_ino);
    }
    for name in previous.keys().filter(|name| !verified.contains_key(*name)) {
        match open_share_dir(&root, name) {
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
            Ok(_) => return Err(invalid("removed share is still present")),
        }
    }
    Ok(verified)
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
pub(super) fn boot_id() -> io::Result<String> {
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
            ..ExpectedShare::default()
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
        let caps = state.caps();
        assert!(caps.starts_with(&BASE_CAPS));
        assert!(caps.contains(&"clipboard_image"));
        assert_eq!(caps.contains(&"same_path"), binds::available());
        assert!(!caps.contains(&REQUIRE_CGROUP_REAP));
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
    async fn sync_binds_checks_instance_and_generation_before_touching_mounts() {
        let scratch = Scratch::new("bind-generation");
        let repo = scratch.0.join("repo");
        fs::create_dir(&repo).unwrap();
        let state = state(&scratch.0);
        let sync = |boot: &str, generation| SyncBinds {
            guestd_boot_id: boot.into(),
            tx_id: "bind-tx".into(),
            generation,
            binds: vec![],
        };
        assert!(state.sync_binds(sync(BOOT, 1)).await.is_err());
        open_fence(&state, 1, &["repo"]).await;
        state.register_bind_fixture("repo", &repo).await;
        assert!(state.sync_binds(sync("other-boot", 1)).await.is_err());
        assert!(state.sync_binds(sync(BOOT, 2)).await.is_err());
        let mut invalid_sync = sync(BOOT, 1);
        invalid_sync.binds.push(crate::protocol::BindSpec {
            share_name: "repo".into(),
            host_path: "/Users/example".into(),
            read_only: false,
        });
        assert!(state.sync_binds(invalid_sync).await.is_err());
        assert!(state.fence().await.verified_bind("repo", 1).is_some());
        state.fence_begin(BOOT, "replace".into(), 2).await.unwrap();
        assert!(state.sync_binds(sync(BOOT, 1)).await.is_err());
        assert!(state.sync_binds(sync(BOOT, 2)).await.is_err());
        let fence = state.fence().await;
        assert!(fence.active_binds.is_empty());
        assert!(fence.verified_bind("repo", 1).is_none());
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
                host_ino,
                ..share(name)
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
            host_ino: Some(ino),
            ..share("repo")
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
    async fn fence_commit_pins_the_guest_inode_without_a_host_inode() {
        let scratch = Scratch::new("fence-pin");
        let repo = scratch.0.join("repo");
        fs::create_dir(&repo).unwrap();
        let state = state(&scratch.0);
        open_fence(&state, 1, &["repo"]).await;
        assert_eq!(
            state.fence().await.expected_inode("repo", 1),
            Some(Some(fs::metadata(repo).unwrap().ino()))
        );
    }

    #[tokio::test]
    async fn fence_commit_requires_a_new_guest_inode_for_a_same_name_replacement() {
        let scratch = Scratch::new("fence-replacement");
        let retired = Scratch::new("fence-retired");
        let repo = scratch.0.join("repo");
        fs::create_dir(&repo).unwrap();
        let old_inode = fs::metadata(&repo).unwrap().ino();
        let state = state(&scratch.0);
        // Even the first transaction has a baseline when the share is already visible.
        state.fence_begin(BOOT, "t".into(), 1).await.unwrap();
        let expected = vec![ExpectedShare {
            require_new_inode: true,
            ..share("repo")
        }];
        assert!(
            state
                .fence_commit(BOOT, "t".into(), 1, expected.clone())
                .await
                .is_err()
        );
        assert!(!state.fence().await.admits("repo", 1));

        fs::rename(&repo, retired.0.join("old")).unwrap();
        fs::create_dir(&repo).unwrap();
        let new_inode = fs::metadata(&repo).unwrap().ino();
        assert_ne!(old_inode, new_inode);
        state
            .fence_commit(BOOT, "t".into(), 1, expected)
            .await
            .unwrap();
        let fence = state.fence().await;
        assert_eq!(fence.expected_inode("repo", 1), Some(Some(new_inode)));
        assert!(fence.previous.is_empty());
        drop(fence);

        // A short disappearance before the next begin cannot erase the committed baseline.
        fs::rename(&repo, retired.0.join("new")).unwrap();
        state.fence_begin(BOOT, "next".into(), 2).await.unwrap();
        assert!(
            state.fence().await.previous["repo"]
                .inodes
                .contains(&new_inode)
        );
    }

    #[tokio::test]
    async fn fence_commit_verifies_full_birth_time() {
        let scratch = Scratch::new("fence-birth-time");
        let repo = scratch.0.join("repo");
        fs::create_dir(&repo).unwrap();
        let dir = open_share_root(&repo).unwrap();
        let (sec, nsec) = birth_time(&dir).unwrap();
        let state = state(&scratch.0);
        state.fence_begin(BOOT, "t".into(), 1).await.unwrap();

        let mut expected = share("repo");
        expected.expected_btime_sec = Some(sec);
        expected.expected_btime_nsec = Some((nsec + 1) % 1_000_000_000);
        assert!(
            state
                .fence_commit(BOOT, "t".into(), 1, vec![expected.clone()])
                .await
                .is_err()
        );
        assert!(!state.fence().await.admits("repo", 1));

        expected.expected_btime_nsec = Some(nsec);
        state
            .fence_commit(BOOT, "t".into(), 1, vec![expected])
            .await
            .unwrap();
        assert!(state.fence().await.admits("repo", 1));
    }

    #[test]
    fn snapshot_rejects_a_directory_on_another_device() {
        let root = Path::new("/");
        assert_ne!(
            fs::metadata(root).unwrap().dev(),
            fs::metadata("/proc").unwrap().dev()
        );
        assert!(verify_snapshot(root, &[share("proc")], &BTreeMap::new()).is_err());
    }

    // Scoped to the fixture, even on blocking worker threads. chmod cannot
    // reproduce VirtioFS EPERM and is ineffective when running as root.
    pub(super) fn check_open(root: &OwnedFd, name: &str) -> io::Result<()> {
        if name == "beta" {
            let path = fs::read_link(format!("/proc/self/fd/{}", root.as_raw_fd()))?;
            for (marker, code) in [
                (".simulate-eperm", libc::EPERM),
                (".simulate-eacces", libc::EACCES),
            ] {
                if path.join(marker).is_file() {
                    return Err(io::Error::from_raw_os_error(code));
                }
            }
        }
        Ok(())
    }

    fn replacement(beta: &Path) -> ExpectedShare {
        let (sec, nsec) = birth_time(&open_share_root(beta).unwrap()).unwrap();
        ExpectedShare {
            require_new_inode: true,
            expected_btime_sec: Some(sec),
            expected_btime_nsec: Some(nsec),
            ..share("beta")
        }
    }

    #[tokio::test]
    async fn denied_known_share_requires_a_fresh_inode_and_verified_birth() {
        let scratch = Scratch::new("denied-new");
        let retired = Scratch::new("denied-old");
        let root = &scratch.0;
        let beta = root.join("beta");
        fs::create_dir(&beta).unwrap();
        let state = state(root);
        open_fence(&state, 1, &["beta"]).await;

        for generation in [2, 3] {
            let marker = root.join(".simulate-eperm");
            fs::write(&marker, b"").unwrap();
            state
                .fence_begin(BOOT, "replace".into(), generation)
                .await
                .unwrap();
            fs::remove_file(marker).unwrap();
            let fence = state.fence().await;
            let check = |item| verify_snapshot(root, &[item], &fence.previous);
            assert!(check(replacement(&beta)).is_err());
            fs::rename(&beta, retired.0.join(generation.to_string())).unwrap();
            fs::create_dir(&beta).unwrap();
            let next = replacement(&beta);
            assert!(
                check(ExpectedShare {
                    require_new_inode: false,
                    ..next.clone()
                })
                .is_err()
            );
            assert!(
                check(ExpectedShare {
                    require_new_inode: true,
                    ..share("beta")
                })
                .is_err()
            );
            assert!(
                check(ExpectedShare {
                    expected_btime_nsec: Some(
                        (next.expected_btime_nsec.unwrap() + 1) % 1_000_000_000
                    ),
                    ..next.clone()
                })
                .is_err()
            );
            drop(fence);
            state
                .fence_commit(BOOT, "replace".into(), generation, vec![next])
                .await
                .unwrap();
            let fence = state.fence().await;
            assert!(fence.previous.is_empty());
            assert_eq!(
                fence.expected_inode("beta", generation),
                Some(Some(fs::metadata(&beta).unwrap().ino()))
            );
        }
    }

    #[tokio::test]
    async fn denied_name_survives_failed_scan_and_superseded_transaction() {
        let scratch = Scratch::new("denied-retry");
        let root = &scratch.0;
        let beta = root.join("beta");
        fs::create_dir(&beta).unwrap();
        let state = state(root);
        fs::write(root.join(".simulate-eperm"), b"").unwrap();
        state.fence_begin(BOOT, "first".into(), 1).await.unwrap();
        fs::rename(root.join(".simulate-eperm"), root.join(".simulate-eacces")).unwrap();
        let error = state.fence_begin(BOOT, "bad".into(), 2).await.unwrap_err();
        assert_eq!(error.raw_os_error(), Some(libc::EACCES));
        fs::remove_file(root.join(".simulate-eacces")).unwrap();
        fs::remove_dir(&beta).unwrap();
        fs::write(&beta, b"file").unwrap();
        state.fence_begin(BOOT, "file".into(), 3).await.unwrap();
        assert!(verify_snapshot(root, &[], &state.fence().await.previous).is_err());
        fs::remove_file(&beta).unwrap();
        symlink(root, &beta).unwrap();
        state.fence_begin(BOOT, "link".into(), 4).await.unwrap();
        assert!(verify_snapshot(root, &[], &state.fence().await.previous).is_err());
        fs::remove_file(&beta).unwrap();
        assert!(
            state
                .fence_commit(BOOT, "file".into(), 3, vec![])
                .await
                .is_err()
        );
        assert!(state.fence().await.previous.contains_key("beta"));
        state
            .fence_commit(BOOT, "link".into(), 4, vec![])
            .await
            .unwrap();
    }

    #[tokio::test]
    async fn fence_denied_beta_requires_confirmed_removal_before_admitting_gamma() {
        let scratch = Scratch::new("denied-committed");
        let root = &scratch.0;
        let beta = root.join("beta");
        fs::create_dir(root.join("alpha")).unwrap();
        fs::create_dir(&beta).unwrap();
        let state = state(root);
        open_fence(&state, 1, &["alpha", "beta"]).await;
        let old = fs::metadata(&beta).unwrap().ino();
        fs::write(root.join(".simulate-eperm"), b"").unwrap();
        let fd = open_share_root(root).unwrap();
        assert_eq!(
            open_share_dir(&fd, "beta").unwrap_err().raw_os_error(),
            Some(libc::EPERM)
        );

        state.fence_begin(BOOT, "add".into(), 2).await.unwrap();
        assert!(!state.fence().await.admits("alpha", 1));
        fs::create_dir(root.join("gamma")).unwrap();
        let expected = vec![share("alpha"), share("gamma")];
        assert!(
            state
                .fence_commit(BOOT, "add".into(), 2, expected.clone())
                .await
                .is_err()
        );
        assert!(!state.fence().await.admits("gamma", 2));
        fs::remove_file(root.join(".simulate-eperm")).unwrap();
        let retired = Scratch::new("unconfirmed");
        fs::rename(&beta, retired.0.join("old")).unwrap();
        fs::create_dir(&beta).unwrap();
        let intermediate = fs::metadata(&beta).unwrap().ino();
        state.fence_begin(BOOT, "retry".into(), 3).await.unwrap();
        {
            let fence = state.fence().await;
            let history = &fence.previous["beta"];
            assert!(history.denied);
            assert_eq!(history.inodes, BTreeSet::from([old, intermediate]));
            assert!(!history.accepts(&replacement(&beta), old));
        }
        fs::remove_dir(&beta).unwrap();
        state
            .fence_commit(BOOT, "retry".into(), 3, expected)
            .await
            .unwrap();
        let fence = state.fence().await;
        assert!(fence.admits("alpha", 3) && fence.admits("gamma", 3));
        assert!(!fence.admits("beta", 3));
    }

    #[tokio::test]
    async fn fence_denied_beta_without_baseline_survives_retry_and_empty_commit() {
        let scratch = Scratch::new("denied-first");
        let root = &scratch.0;
        let beta = root.join("beta");
        fs::create_dir(&beta).unwrap();
        fs::write(root.join(".simulate-eperm"), b"").unwrap();
        let state = state(root);
        state.fence_begin(BOOT, "first".into(), 1).await.unwrap();
        assert!(
            state
                .fence_commit(BOOT, "first".into(), 1, vec![])
                .await
                .is_err()
        );
        // A retry that no longer lists beta must not forget the unresolved name.
        fs::remove_file(root.join(".simulate-eperm")).unwrap();
        fs::remove_dir(&beta).unwrap();
        state.fence_begin(BOOT, "next".into(), 2).await.unwrap();
        fs::create_dir(&beta).unwrap();
        assert!(
            state
                .fence_commit(BOOT, "next".into(), 2, vec![])
                .await
                .is_err()
        );
        // A later successful scan cannot retroactively establish the original inode.
        state.fence_begin(BOOT, "visible".into(), 3).await.unwrap();
        let retired = Scratch::new("denied-visible");
        fs::rename(&beta, retired.0.join("old")).unwrap();
        fs::create_dir(&beta).unwrap();
        let expected = replacement(&beta);
        assert!(
            state
                .fence_commit(BOOT, "visible".into(), 3, vec![expected])
                .await
                .is_err()
        );
        assert_eq!(state.fence().await.active, None);
        fs::remove_dir(&beta).unwrap();
        state.fence_begin(BOOT, "remove".into(), 4).await.unwrap();
        state
            .fence_commit(BOOT, "remove".into(), 4, vec![])
            .await
            .unwrap();
        assert!(state.fence().await.previous.is_empty());
        state.fence_begin(BOOT, "add".into(), 5).await.unwrap();
        fs::create_dir(&beta).unwrap();
        state
            .fence_commit(BOOT, "add".into(), 5, vec![replacement(&beta)])
            .await
            .unwrap();
        assert!(state.fence().await.admits("beta", 5));
    }

    #[tokio::test]
    async fn fence_commit_waits_until_a_removed_share_is_absent() {
        let scratch = Scratch::new("fence-removed");
        let repo = scratch.0.join("repo");
        fs::create_dir(&repo).unwrap();
        let state = state(&scratch.0);
        state.fence_begin(BOOT, "t".into(), 1).await.unwrap();

        assert!(
            state
                .fence_commit(BOOT, "t".into(), 1, vec![])
                .await
                .is_err()
        );
        assert_eq!(state.fence().await.active, None);

        fs::remove_dir(&repo).unwrap();
        fs::write(&repo, b"still present").unwrap();
        assert!(
            state
                .fence_commit(BOOT, "t".into(), 1, vec![])
                .await
                .is_err()
        );
        fs::remove_file(repo).unwrap();
        state
            .fence_commit(BOOT, "t".into(), 1, vec![])
            .await
            .unwrap();
        assert_eq!(state.fence().await.active, Some(1));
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
