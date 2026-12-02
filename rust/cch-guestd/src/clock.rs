use std::{
    io,
    num::NonZeroU64,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

#[cfg(target_os = "linux")]
pub(crate) fn sync_time(unix_secs: NonZeroU64) -> io::Result<bool> {
    let target = libc::timespec {
        tv_sec: unix_secs
            .get()
            .try_into()
            .map_err(|_| crate::protocol::invalid("Unix timestamp is out of range"))?,
        tv_nsec: 0,
    };
    // On Linux SystemTime::now() reads CLOCK_REALTIME. Keep the fractional
    // seconds when measuring the drift even though the wire value is integral.
    adjust_if_needed(unix_secs, SystemTime::now(), || {
        // SAFETY: target is a readable, initialized timespec.
        if unsafe { libc::clock_settime(libc::CLOCK_REALTIME, &target) } != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    })
}

fn adjust_if_needed(
    unix_secs: NonZeroU64,
    current: SystemTime,
    set_clock: impl FnOnce() -> io::Result<()>,
) -> io::Result<bool> {
    let target = UNIX_EPOCH
        .checked_add(Duration::from_secs(unix_secs.get()))
        .ok_or_else(|| crate::protocol::invalid("Unix timestamp is out of range"))?;
    let drift = target
        .duration_since(current)
        .unwrap_or_else(|error| error.duration());
    if drift <= Duration::from_secs(2) {
        return Ok(false);
    }
    set_clock()?;
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn corrects_clock_only_when_drift_exceeds_two_seconds_in_either_direction() {
        let unix_secs = NonZeroU64::new(1_796_180_000).unwrap();
        let target = UNIX_EPOCH + Duration::from_secs(unix_secs.get());
        let threshold = Duration::from_secs(2);
        let outside = threshold + Duration::from_millis(1);

        for current in [target, target - threshold, target + threshold] {
            assert!(!adjust_if_needed(unix_secs, current, || panic!("clock changed")).unwrap());
        }
        for current in [target - outside, target + outside] {
            let mut adjusted = false;
            assert!(
                adjust_if_needed(unix_secs, current, || {
                    adjusted = true;
                    Ok(())
                })
                .unwrap()
            );
            assert!(adjusted);
        }
        let error = adjust_if_needed(unix_secs, target - outside, || {
            Err(io::ErrorKind::PermissionDenied.into())
        })
        .unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::PermissionDenied);
    }
}
