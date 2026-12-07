use std::{
    io,
    process::{ExitStatus, Stdio},
    time::Duration,
};

use tokio::{
    io::AsyncReadExt,
    process::{ChildStdout, Command},
    time::{Instant, timeout_at},
};

pub(crate) async fn bounded_output(
    command: Command,
    max: usize,
    duration: Duration,
) -> io::Result<(ExitStatus, Vec<u8>)> {
    let run = bounded_partial_output(command, max, duration).await?;
    match run.end {
        End::Exited(status) => Ok((status, run.output)),
        End::Overflow => Err(io::Error::other("guest subprocess output exceeds limit")),
        End::TimedOut => Err(io::Error::new(
            io::ErrorKind::TimedOut,
            "guest subprocess timed out",
        )),
    }
}

/// How a [`bounded_partial_output`] child ended; it is killed unless it exited on its own.
#[derive(Debug)]
pub(crate) enum End {
    Exited(ExitStatus),
    Overflow,
    TimedOut,
}

/// What a child wrote (at most `max` bytes) and how it ended.
pub(crate) struct Partial {
    pub(crate) end: End,
    pub(crate) output: Vec<u8>,
}

/// Like [`bounded_output`], but a deadline or an oversized output keeps the first `max` bytes
/// the child already wrote instead of discarding them. A child that did not exit is killed and
/// reaped in the background, so one stuck in the kernel cannot hold the caller past `duration`.
pub(crate) async fn bounded_partial_output(
    mut command: Command,
    max: usize,
    duration: Duration,
) -> io::Result<Partial> {
    command.stdout(Stdio::piped());
    let mut child = command.spawn()?;
    let mut out = child
        .stdout
        .take()
        .ok_or_else(|| io::Error::other("missing child stdout"))?;
    let deadline = Instant::now() + duration;
    let mut output = Vec::new();
    let end = match timeout_at(deadline, read_up_to(&mut out, &mut output, max)).await {
        Ok(Ok(true)) => match timeout_at(deadline, child.wait()).await {
            Ok(status) => End::Exited(status?),
            Err(_) => End::TimedOut,
        },
        Ok(Ok(false)) => End::Overflow,
        Ok(Err(error)) => return Err(error),
        Err(_) => End::TimedOut,
    };
    drop(out);
    if !matches!(end, End::Exited(_)) {
        let _ = child.start_kill();
        tokio::spawn(async move {
            let _ = child.wait().await;
        });
    }
    Ok(Partial { end, output })
}

/// Reads until EOF (`true`) or until more than `max` bytes arrive (`false`, keeping `max`).
async fn read_up_to(out: &mut ChildStdout, output: &mut Vec<u8>, max: usize) -> io::Result<bool> {
    let mut buffer = [0u8; 4096];
    loop {
        let read = out.read(&mut buffer).await?;
        if read == 0 {
            return Ok(true);
        }
        if output.len() + read > max {
            output.extend_from_slice(&buffer[..max - output.len()]);
            return Ok(false);
        }
        output.extend_from_slice(&buffer[..read]);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sh(script: &str) -> Command {
        let mut command = Command::new("/bin/sh");
        command.arg("-c").arg(script).kill_on_drop(true);
        command
    }

    fn run(script: &str, max: usize, millis: u64) -> io::Result<Partial> {
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
            .block_on(bounded_partial_output(
                sh(script),
                max,
                Duration::from_millis(millis),
            ))
    }

    #[test]
    fn output_written_before_a_deadline_or_overflow_is_kept() {
        let done = run("printf 'a\\n'; exit 3", 16, 2000).unwrap();
        assert!(matches!(done.end, End::Exited(status) if status.code() == Some(3)));
        assert_eq!(done.output, b"a\n");

        let started = std::time::Instant::now();
        let slow = run("printf 'a\\n'; exec sleep 5", 16, 300).unwrap();
        assert!(matches!(slow.end, End::TimedOut));
        assert_eq!(slow.output, b"a\n");
        assert!(started.elapsed() < Duration::from_secs(2));

        let big = run("printf 'abcdef'; exec sleep 5", 4, 2000).unwrap();
        assert!(matches!(big.end, End::Overflow));
        assert_eq!(big.output, b"abcd");
    }

    #[test]
    fn a_killed_child_is_reaped_without_holding_the_caller() {
        let dir = std::env::temp_dir().join(format!("cch-bounded-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let pid_file = dir.join("pid");
        let alive = |pid: &str| {
            std::process::Command::new("kill")
                .args(["-0", pid])
                .stderr(std::process::Stdio::null())
                .status()
                .unwrap()
                .success()
        };
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
            .block_on(async {
                // Ignores SIGTERM and never exits on its own.
                let script = format!(
                    "echo $$ > '{}'; trap '' TERM; printf 'a\\n'; exec sleep 30",
                    pid_file.display()
                );
                let started = std::time::Instant::now();
                let run = bounded_partial_output(sh(&script), 16, Duration::from_millis(300))
                    .await
                    .unwrap();
                assert!(matches!(run.end, End::TimedOut));
                assert_eq!(run.output, b"a\n");
                assert!(
                    started.elapsed() < Duration::from_secs(1),
                    "{:?}",
                    started.elapsed()
                );
                // The background reaper still kills and collects it.
                let pid = std::fs::read_to_string(&pid_file).unwrap();
                let pid = pid.trim();
                let until = std::time::Instant::now() + Duration::from_secs(5);
                while alive(pid) && std::time::Instant::now() < until {
                    tokio::time::sleep(Duration::from_millis(20)).await;
                }
                assert!(!alive(pid), "child {pid} still running");
            });
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn bounded_output_still_fails_on_deadline_or_overflow() {
        let block = |future| {
            tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .unwrap()
                .block_on(future)
        };
        let (status, output) =
            block(bounded_output(sh("printf ok"), 2, Duration::from_secs(2))).unwrap();
        assert!(status.success());
        assert_eq!(output, b"ok");
        let error = block(bounded_output(
            sh("exec sleep 5"),
            2,
            Duration::from_millis(200),
        ))
        .unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::TimedOut);
        assert!(block(bounded_output(sh("printf abc"), 2, Duration::from_secs(2))).is_err());
    }
}
