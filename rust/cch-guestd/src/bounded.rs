use std::{io, process::Stdio, time::Duration};

use tokio::{io::AsyncReadExt, process::Command, time::timeout};

pub(crate) async fn bounded_output(
    mut command: Command,
    max: usize,
    duration: Duration,
) -> io::Result<(std::process::ExitStatus, Vec<u8>)> {
    command.stdout(Stdio::piped());
    let mut child = command.spawn()?;
    let out = child
        .stdout
        .take()
        .ok_or_else(|| io::Error::other("missing child stdout"))?;
    timeout(duration, async {
        let mut output = Vec::new();
        out.take((max + 1) as u64).read_to_end(&mut output).await?;
        if output.len() > max {
            return Err(io::Error::other("guest subprocess output exceeds limit"));
        }
        Ok((child.wait().await?, output))
    })
    .await
    .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "guest subprocess timed out"))?
}
