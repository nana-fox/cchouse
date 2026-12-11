//! #288: the Mac's light / dark appearance for GTK and Chromium.
//!
//! `cch-set-color-scheme` (the App's copy in /mnt/cchbin, run as the desktop user) writes GTK's
//! settings.ini, which Chromium reads when it starts, and the dconf key that xdg-desktop-portal-gtk
//! relays to a running Chromium. Chromium starts with the desktop session, in parallel with guestd, so
//! the scheme at boot comes from the VM itself: the App attaches the `cchdark` virtiofs tag when it is
//! dark, and guestd applies that scheme as it starts, before the host connects. That is early, not
//! ordered: Chromium usually reads settings.ini afterwards, but nothing waits for it, and a Chromium that
//! started first (without the portal) picks the scheme up at its next start. The host's later
//! `color_scheme` ops, and the desktop becoming ready (the session bus exists only then), apply the
//! latest scheme again.
//!
//! The helper runs on a worker task, never on the control connection: `color_scheme` only records the
//! latest scheme, so a slow helper cannot hold up `ping` or the share fence, and changes that arrive
//! while it runs collapse into one run with the newest scheme.

use std::{
    fs, io,
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};

use tokio::sync::watch;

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

pub(crate) struct Appearance {
    helper: PathBuf,
    /// The latest scheme; the worker applies it, and exits once this is dropped.
    scheme: watch::Sender<Option<ColorScheme>>,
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
        let (scheme, latest) = watch::channel(boot);
        tokio::spawn(apply_latest(user, helper.clone(), latest, ready));
        Self { helper, scheme }
    }

    /// Records the scheme and returns at once; the worker applies it.
    pub(crate) fn set(&self, scheme: ColorScheme) -> io::Result<()> {
        if !self.helper.is_file() {
            return Err(invalid("color scheme helper unavailable"));
        }
        self.scheme.send_replace(Some(scheme));
        Ok(())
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
    mut scheme: watch::Receiver<Option<ColorScheme>>,
    mut ready: watch::Receiver<Option<Geometry>>,
) {
    let mut desktop = true;
    loop {
        let latest = *scheme.borrow_and_update();
        if let Some(latest) = latest
            && let Err(error) = apply(&user, &helper, latest).await
        {
            eprintln!("cch-guestd: color scheme {}: {error}", latest.as_str());
        }
        // Wait for a newer scheme, or for the desktop to become ready.
        loop {
            tokio::select! {
                changed = scheme.changed() => {
                    if changed.is_err() {
                        return;
                    }
                    break;
                }
                changed = ready.changed(), if desktop => match changed {
                    Ok(()) if ready.borrow_and_update().is_some() => break,
                    Ok(()) => {}
                    Err(_) => desktop = false,
                },
            }
        }
    }
}

async fn apply(user: &GuestUser, helper: &Path, scheme: ColorScheme) -> io::Result<()> {
    if !helper.is_file() {
        return Err(invalid("color scheme helper unavailable"));
    }
    let mut command = user.command(helper, Spawn::default())?;
    command.arg(scheme.as_str());
    let (status, _) = bounded_output(command, 4096, Duration::from_secs(5))
        .await
        .map_err(|_| invalid("color scheme helper unavailable"))?;
    if !status.success() {
        return Err(invalid("could not update color scheme"));
    }
    Ok(())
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
