//! #288: the Mac's light / dark appearance for GTK and Chromium.
//!
//! The App ships `cch-set-color-scheme` in /mnt/cchbin. It sets GTK's startup preference and
//! notifies running clients through xsettingsd and, when installed, the desktop portal via dconf.
//! Chromium and guestd start in parallel. The `cchdark` virtiofs tag lets us apply the boot scheme
//! before the host connects. Desktop readiness and the host's later `color_scheme` ops replay the
//! latest scheme once the desktop services are available.
//!
//! One watch channel coalesces scale and theme together. Scale requests await an actual
//! application result off the control lane. Scheme requests only acknowledge admission.

use std::{
    fs, io,
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};

use tokio::{sync::watch, time::timeout};

use super::{
    desktop::Geometry,
    user::{GuestUser, Spawn, bounded_output},
};
use crate::protocol::{ColorScheme, invalid};

/// Shipped with the App rather than baked into the disk, so every existing disk has it.
const HELPER: &str = "/mnt/cchbin/cch-set-color-scheme";
/// Where the kernel lists the VM's virtiofs devices, mounted or not.
const VIRTIOFS: &str = "/sys/fs/virtiofs";
const DARK_TAG: &str = "cchdark";

const RETRIES: [Duration; 3] = [
    Duration::from_millis(250),
    Duration::from_secs(1),
    Duration::from_secs(3),
];

#[derive(Clone, Default)]
struct Desired {
    scheme: Option<ColorScheme>,
    scale: Option<u8>,
    // Shared with subsequent color-only updates until a scale replaces this one.
    reply: Option<watch::Sender<Option<bool>>>,
}

pub(crate) struct Appearance {
    helper: PathBuf,
    desired: watch::Sender<Desired>,
}

impl Appearance {
    pub(crate) fn new(user: Arc<GuestUser>, ready: watch::Receiver<Option<Geometry>>) -> Self {
        Self::with(user, ready, HELPER.into(), boot_scheme(Path::new(VIRTIOFS)))
    }

    pub(super) fn with(
        user: Arc<GuestUser>,
        ready: watch::Receiver<Option<Geometry>>,
        helper: PathBuf,
        boot: Option<ColorScheme>,
    ) -> Self {
        let (desired, latest) = watch::channel(Desired {
            scheme: boot,
            ..Desired::default()
        });
        tokio::spawn(apply_latest(user, helper.clone(), latest, ready));
        Self { helper, desired }
    }

    /// Records the scheme and returns at once; the worker applies it.
    pub(crate) fn set(&self, scheme: ColorScheme) -> io::Result<()> {
        if !self.helper.is_file() {
            return Err(invalid("color scheme helper unavailable"));
        }
        self.desired
            .send_modify(|value| value.scheme = Some(scheme));
        Ok(())
    }

    pub(crate) fn replay(&self) {
        self.desired.send_modify(|_| {});
    }

    pub(crate) async fn scale(&self, scale: u8) -> io::Result<()> {
        if !self.helper.is_file() {
            return Err(invalid("display scale helper unavailable"));
        }
        let (tx, mut rx) = watch::channel(None);
        self.desired.send_modify(|value| {
            value.scale = Some(scale);
            value.reply = Some(tx);
        });
        // If coalesced away before application, the sender closes without a success.
        if matches!(
            timeout(Duration::from_secs(3), rx.changed()).await,
            Ok(Ok(()))
        ) && *rx.borrow() == Some(true)
        {
            Ok(())
        } else {
            Err(invalid("could not update display scale"))
        }
    }
}

/// The scheme the App booted the VM with: dark only with the `cchdark` tag. Without the virtiofs
/// listing nothing is known, and the host's `color_scheme` decides.
fn boot_scheme(virtiofs: &Path) -> Option<ColorScheme> {
    let devices = fs::read_dir(virtiofs).ok()?;
    let dark = devices.flatten().any(|device| {
        fs::read_to_string(device.path().join("tag")).is_ok_and(|tag| tag.trim() == DARK_TAG)
    });
    Some(if dark {
        ColorScheme::Dark
    } else {
        ColorScheme::Light
    })
}

async fn apply_latest(
    user: Arc<GuestUser>,
    helper: PathBuf,
    mut desired: watch::Receiver<Desired>,
    mut ready: watch::Receiver<Option<Geometry>>,
) {
    let mut desktop = true;
    let mut retry = 0;
    loop {
        let value = desired.borrow_and_update().clone();
        let mut delay = None;
        if value.scheme.is_some() || value.scale.is_some() {
            let result = apply(&user, &helper, &value, &desired).await;
            let Ok(changed) = desired.has_changed() else {
                return;
            };
            if changed {
                retry = 0;
                continue;
            }
            if let Some(reply) = &value.reply {
                reply.send_if_modified(|status| {
                    if status.is_some() {
                        return false;
                    }
                    *status = Some(result.is_ok());
                    true
                });
            }
            let error = match result {
                Ok(Applied::Complete) => None,
                Ok(Applied::ThemeFailed) => Some(invalid("could not update GTK theme or dconf")),
                Err(error) => Some(error),
            };
            if let Some(error) = error {
                eprintln!("cch-guestd: appearance: {error}");
                delay = RETRIES.get(retry).copied();
            }
        }
        drop(value);
        loop {
            tokio::select! {
                biased;
                changed = desired.changed() => {
                    if changed.is_err() { return; }
                    retry = 0;
                    break;
                }
                changed = ready.changed(), if desktop => match changed {
                    Ok(()) if ready.borrow_and_update().is_some() => {
                        retry = 0;
                        break;
                    }
                    Ok(()) => {}
                    Err(_) => desktop = false,
                },
                () = tokio::time::sleep(delay.unwrap_or_default()), if delay.is_some() => {
                    retry += 1;
                    break;
                }
            }
        }
    }
}

enum Applied {
    Complete,
    // The scale has been confirmed. Retry the scheme without failing that request.
    ThemeFailed,
}

// The helper exits between the two GTK notifications. No guest lock or subprocess
// survives the wait. A newer watch revision invalidates the pending second publish.
async fn apply(
    user: &GuestUser,
    helper: &Path,
    value: &Desired,
    desired: &watch::Receiver<Desired>,
) -> io::Result<Applied> {
    const NEEDS_SECOND_THEME: i32 = 10;
    const THEME_FAILED: i32 = 11;
    for finish in [false, true] {
        let mut command = user.command(helper, Spawn::default())?;
        command.arg(value.scheme.map_or("-", ColorScheme::as_str));
        if let Some(scale) = value.scale {
            command.arg(scale.to_string());
        }
        if finish {
            command.arg("--finish");
        }
        let (status, _) = bounded_output(command, 4096, Duration::from_secs(5))
            .await
            .map_err(|_| invalid("appearance helper unavailable"))?;
        match status.code() {
            Some(0) => return Ok(Applied::Complete),
            Some(THEME_FAILED) => return Ok(Applied::ThemeFailed),
            Some(NEEDS_SECOND_THEME) if !finish => {}
            _ => break,
        }
        tokio::time::sleep(Duration::from_millis(500)).await;
        if desired.has_changed().unwrap_or(true) {
            return Err(invalid("appearance superseded"));
        }
    }
    Err(invalid("could not update guest appearance"))
}

#[cfg(test)]
mod tests {
    use std::{fs, os::unix::fs::PermissionsExt};

    use super::*;
    use crate::linux::state::tests::Scratch;

    /// A helper that records its argument, like `cch-set-color-scheme` records the scheme.
    fn recorder(scratch: &Scratch, name: &str, exit: u8) -> PathBuf {
        let path = scratch.0.join(name);
        let log = scratch.0.join("applied");
        fs::write(
            &path,
            format!(
                "#!/bin/sh\nprintf '%s\\n' \"{name} $1\" >> '{}'\nexit {exit}\n",
                log.display()
            ),
        )
        .unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
        path
    }

    fn applied(scratch: &Scratch) -> Vec<String> {
        fs::read_to_string(scratch.0.join("applied"))
            .unwrap_or_default()
            .lines()
            .map(str::to_owned)
            .collect()
    }

    fn user(scratch: &Scratch) -> Arc<GuestUser> {
        Arc::new(GuestUser::current(scratch.0.clone()))
    }

    fn appearance(
        scratch: &Scratch,
        helper: PathBuf,
        boot: Option<ColorScheme>,
    ) -> (watch::Sender<Option<Geometry>>, Appearance) {
        let (ready, ready_rx) = watch::channel(None);
        let appearance = Appearance::with(user(scratch), ready_rx, helper, boot);
        (ready, appearance)
    }

    async fn until_applied(scratch: &Scratch, count: usize) -> Vec<String> {
        for _ in 0..500 {
            if applied(scratch).len() >= count {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        applied(scratch)
    }

    #[tokio::test]
    async fn transient_failure_retries_without_another_host_message() {
        let scratch = Scratch::new("appearance-retry");
        let helper = recorder(&scratch, "helper", 1);
        let (_ready, appearance) = appearance(&scratch, helper, None);
        appearance.set(ColorScheme::Dark).unwrap();
        assert_eq!(until_applied(&scratch, 1).await, ["helper dark"]);
        recorder(&scratch, "helper", 0);
        assert_eq!(
            until_applied(&scratch, 2).await,
            ["helper dark", "helper dark"]
        );
    }

    #[tokio::test]
    async fn scale_reports_first_application_and_replays_both_fields() {
        let scratch = Scratch::new("appearance-scale");
        let helper = scratch.0.join("helper");
        fs::write(
            &helper,
            format!(
                "#!/bin/sh\necho \"$*\" >> '{0}/applied'\nexit $(cat '{0}/status')\n",
                scratch.0.display()
            ),
        )
        .unwrap();
        fs::set_permissions(&helper, fs::Permissions::from_mode(0o755)).unwrap();
        let status = scratch.0.join("status");
        let (ready, appearance) = appearance(&scratch, helper, None);
        fs::write(&status, "1").unwrap();
        assert!(appearance.scale(2).await.is_err());
        fs::write(&status, "11").unwrap();
        appearance.set(ColorScheme::Dark).unwrap();
        appearance.scale(1).await.unwrap();
        // A GTK or dconf failure retries even though XSettings already confirmed DPI.
        assert_eq!(
            until_applied(&scratch, 3).await,
            ["- 2", "dark 1", "dark 1"]
        );
        fs::write(&status, "0").unwrap();
        appearance.set(ColorScheme::Light).unwrap();
        assert_eq!(until_applied(&scratch, 4).await.last().unwrap(), "light 1");
        appearance.replay();
        assert_eq!(until_applied(&scratch, 5).await.last().unwrap(), "light 1");
        ready.send_replace(Some(Geometry {
            width: 1280,
            height: 800,
        }));
        assert_eq!(until_applied(&scratch, 6).await.last().unwrap(), "light 1");
        tokio::time::sleep(Duration::from_millis(1150)).await;
        assert_eq!(
            applied(&scratch).len(),
            6,
            "stale retries must be cancelled"
        );
    }

    #[tokio::test]
    async fn a_new_revision_discards_the_pending_second_theme() {
        let scratch = Scratch::new("appearance-finish");
        let helper = scratch.0.join("helper");
        fs::write(
            &helper,
            format!(
                "#!/bin/sh\necho \"$*\" >> '{}/applied'\n[ \"$2\" = --finish ] || exit 10\n",
                scratch.0.display()
            ),
        )
        .unwrap();
        fs::set_permissions(&helper, fs::Permissions::from_mode(0o755)).unwrap();
        let (_ready, appearance) = appearance(&scratch, helper, Some(ColorScheme::Dark));
        assert_eq!(until_applied(&scratch, 1).await, ["dark"]);
        appearance.set(ColorScheme::Light).unwrap();
        assert_eq!(
            until_applied(&scratch, 3).await,
            ["dark", "light", "light --finish"]
        );
    }

    #[tokio::test]
    async fn a_persistent_failure_stops_after_three_retries() {
        let scratch = Scratch::new("appearance-budget");
        let begin = std::time::Instant::now();
        let (_ready, _appearance) = appearance(
            &scratch,
            recorder(&scratch, "helper", 1),
            Some(ColorScheme::Dark),
        );
        assert_eq!(until_applied(&scratch, 4).await.len(), 4);
        assert!(begin.elapsed() >= Duration::from_millis(4250));
        tokio::time::sleep(Duration::from_millis(400)).await;
        assert_eq!(applied(&scratch).len(), 4);
    }

    #[tokio::test]
    async fn runs_the_helper_with_the_scheme() {
        let scratch = Scratch::new("appearance-helper");
        let (_ready, appearance) = appearance(&scratch, recorder(&scratch, "helper", 0), None);
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(
            applied(&scratch).is_empty(),
            "nothing before a scheme is known"
        );
        appearance.set(ColorScheme::Dark).unwrap();
        assert_eq!(until_applied(&scratch, 1).await, ["helper dark"]);
        appearance.set(ColorScheme::Light).unwrap();
        assert_eq!(
            until_applied(&scratch, 2).await,
            ["helper dark", "helper light"]
        );
    }

    #[tokio::test]
    async fn the_boot_scheme_applies_before_the_host_sends_one() {
        let scratch = Scratch::new("appearance-boot");
        let (_ready, _appearance) = appearance(
            &scratch,
            recorder(&scratch, "helper", 0),
            Some(ColorScheme::Dark),
        );
        assert_eq!(until_applied(&scratch, 1).await, ["helper dark"]);
    }

    #[test]
    fn the_dark_virtiofs_tag_is_the_boot_scheme() {
        let scratch = Scratch::new("appearance-virtiofs");
        let sysfs = scratch.0.join("virtiofs");
        assert_eq!(boot_scheme(&sysfs), None, "no listing: the host decides");
        for (device, tag) in [("0", "cchbin\n"), ("1", "cchshare\n")] {
            fs::create_dir_all(sysfs.join(device)).unwrap();
            fs::write(sysfs.join(device).join("tag"), tag).unwrap();
        }
        assert_eq!(boot_scheme(&sysfs), Some(ColorScheme::Light));
        fs::create_dir_all(sysfs.join("2")).unwrap();
        fs::write(sysfs.join("2/tag"), "cchdark\n").unwrap();
        assert_eq!(boot_scheme(&sysfs), Some(ColorScheme::Dark));
    }

    #[tokio::test]
    async fn a_slow_helper_never_holds_up_set_and_runs_once_more_with_the_newest_scheme() {
        let scratch = Scratch::new("appearance-slow");
        let helper = scratch.0.join("slow");
        let log = scratch.0.join("applied");
        let started = scratch.0.join("started");
        fs::write(
            &helper,
            format!(
                "#!/bin/sh\n: > '{}'\nsleep 1\nprintf '%s\\n' \"slow $1\" >> '{}'\n",
                started.display(),
                log.display()
            ),
        )
        .unwrap();
        fs::set_permissions(&helper, fs::Permissions::from_mode(0o755)).unwrap();
        let (_ready, appearance) = appearance(&scratch, helper, None);
        let begin = std::time::Instant::now();
        appearance.set(ColorScheme::Dark).unwrap();
        for _ in 0..500 {
            if started.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        assert!(started.exists());
        // While the first run sleeps, every change returns at once and only the last one is kept.
        for scheme in [ColorScheme::Light, ColorScheme::Dark, ColorScheme::Light] {
            appearance.set(scheme).unwrap();
        }
        assert!(begin.elapsed() < Duration::from_millis(900));
        assert_eq!(
            until_applied(&scratch, 2).await,
            ["slow dark", "slow light"]
        );
        tokio::time::sleep(Duration::from_millis(1200)).await;
        assert_eq!(applied(&scratch), ["slow dark", "slow light"]);
    }

    #[tokio::test]
    async fn a_missing_helper_is_an_error_and_a_failing_one_does_not_stop_the_worker() {
        let scratch = Scratch::new("appearance-missing");
        for path in [scratch.0.join("none"), scratch.0.clone()] {
            let (_ready, missing) = appearance(&scratch, path, None);
            let error = missing.set(ColorScheme::Dark).unwrap_err();
            assert_eq!(error.to_string(), "color scheme helper unavailable");
        }
        let (_ready, failing) = appearance(&scratch, recorder(&scratch, "failing", 1), None);
        failing.set(ColorScheme::Dark).unwrap();
        assert_eq!(until_applied(&scratch, 1).await, ["failing dark"]);
        failing.set(ColorScheme::Light).unwrap();
        assert_eq!(
            until_applied(&scratch, 2).await,
            ["failing dark", "failing light"]
        );
    }

    #[tokio::test]
    async fn the_desktop_becoming_ready_applies_the_last_scheme_again() {
        let scratch = Scratch::new("appearance-ready");
        let (ready, appearance) = appearance(&scratch, recorder(&scratch, "helper", 0), None);
        let geometry = Some(Geometry {
            width: 1280,
            height: 800,
        });
        // Nothing to apply before the host has sent a scheme.
        ready.send_replace(geometry);
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(applied(&scratch).is_empty());
        ready.send_replace(None);
        appearance.set(ColorScheme::Dark).unwrap();
        assert_eq!(until_applied(&scratch, 1).await, ["helper dark"]);
        ready.send_replace(geometry);
        assert_eq!(
            until_applied(&scratch, 2).await,
            ["helper dark", "helper dark"]
        );
    }
}
