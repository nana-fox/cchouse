//! #288: the Mac's light / dark appearance for GTK and Chromium.
//!
//! `cch-set-color-scheme` (the App's copy in /mnt/cchbin, run as the desktop user) writes GTK's
//! settings.ini, which Chromium reads when it starts, and the dconf key that xdg-desktop-portal-gtk
//! relays to a running Chromium. The host sends the scheme as soon as it connects, usually before X
//! starts, when there is no session bus yet, so the last scheme is applied again whenever the
//! desktop becomes ready.

use std::{
    io,
    path::PathBuf,
    sync::{Arc, Weak},
    time::Duration,
};

use tokio::sync::{Mutex, watch};

use super::{
    desktop::Geometry,
    user::{GuestUser, Spawn, bounded_output},
};
use crate::protocol::{ColorScheme, invalid};

/// Shipped with the App rather than baked into the disk, so every existing disk has it.
const HELPER: &str = "/mnt/cchbin/cch-set-color-scheme";

pub(crate) struct Appearance {
    user: Arc<GuestUser>,
    helper: PathBuf,
    /// The last scheme from the host. Held across a helper run so runs never interleave.
    scheme: Mutex<Option<ColorScheme>>,
}

impl Appearance {
    pub(crate) fn new(user: Arc<GuestUser>, ready: watch::Receiver<Option<Geometry>>) -> Arc<Self> {
        Self::with_helper(user, ready, HELPER.into())
    }

    fn with_helper(
        user: Arc<GuestUser>,
        ready: watch::Receiver<Option<Geometry>>,
        helper: PathBuf,
    ) -> Arc<Self> {
        let appearance = Arc::new(Self {
            user,
            helper,
            scheme: Mutex::new(None),
        });
        tokio::spawn(follow_desktop(Arc::downgrade(&appearance), ready));
        appearance
    }

    pub(crate) async fn set(&self, scheme: ColorScheme) -> io::Result<()> {
        let mut current = self.scheme.lock().await;
        *current = Some(scheme);
        self.apply(scheme).await
    }

    async fn reapply(&self) {
        let current = self.scheme.lock().await;
        if let Some(scheme) = *current {
            let _ = self.apply(scheme).await;
        }
    }

    async fn apply(&self, scheme: ColorScheme) -> io::Result<()> {
        if !self.helper.is_file() {
            return Err(invalid("color scheme helper unavailable"));
        }
        let mut command = self.user.command(&self.helper, Spawn::default())?;
        command.arg(scheme.as_str());
        let (status, _) = bounded_output(command, 4096, Duration::from_secs(5))
            .await
            .map_err(|_| invalid("color scheme helper unavailable"))?;
        if !status.success() {
            return Err(invalid("could not update color scheme"));
        }
        Ok(())
    }
}

async fn follow_desktop(
    appearance: Weak<Appearance>,
    mut ready: watch::Receiver<Option<Geometry>>,
) {
    while ready.changed().await.is_ok() {
        if ready.borrow_and_update().is_none() {
            continue;
        }
        let Some(appearance) = appearance.upgrade() else {
            return;
        };
        appearance.reapply().await;
    }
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

    #[tokio::test]
    async fn runs_the_helper_with_the_scheme() {
        let scratch = Scratch::new("appearance-helper");
        let (_ready, ready_rx) = watch::channel(None);
        let helper = recorder(&scratch, "helper", 0);
        let appearance = Appearance::with_helper(user(&scratch), ready_rx, helper);
        appearance.set(ColorScheme::Dark).await.unwrap();
        appearance.set(ColorScheme::Light).await.unwrap();
        assert_eq!(applied(&scratch), ["helper dark", "helper light"]);
    }

    #[tokio::test]
    async fn a_missing_or_failing_helper_is_an_error() {
        let scratch = Scratch::new("appearance-missing");
        let (_ready, ready_rx) = watch::channel(None);
        for path in [scratch.0.join("none"), scratch.0.clone()] {
            let missing = Appearance::with_helper(user(&scratch), ready_rx.clone(), path);
            let error = missing.set(ColorScheme::Dark).await.unwrap_err();
            assert_eq!(error.to_string(), "color scheme helper unavailable");
        }
        let failing = recorder(&scratch, "failing", 1);
        let failing = Appearance::with_helper(user(&scratch), ready_rx, failing);
        let error = failing.set(ColorScheme::Dark).await.unwrap_err();
        assert_eq!(error.to_string(), "could not update color scheme");
    }

    #[tokio::test]
    async fn the_desktop_becoming_ready_applies_the_last_scheme_again() {
        let scratch = Scratch::new("appearance-ready");
        let (ready, ready_rx) = watch::channel(None);
        let helper = recorder(&scratch, "helper", 0);
        let appearance = Appearance::with_helper(user(&scratch), ready_rx, helper);
        let geometry = Some(Geometry {
            width: 1280,
            height: 800,
        });
        // Nothing to apply before the host has sent a scheme.
        ready.send_replace(geometry);
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(applied(&scratch).is_empty());
        ready.send_replace(None);
        appearance.set(ColorScheme::Dark).await.unwrap();
        ready.send_replace(geometry);
        for _ in 0..200 {
            if applied(&scratch).len() == 2 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        assert_eq!(applied(&scratch), ["helper dark", "helper dark"]);
    }
}
