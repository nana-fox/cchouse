use std::{
    io::{self, BufRead, BufReader, Read, Write},
    os::unix::net::UnixStream,
    time::Duration,
};

use cch_guestd::protocol::{MAX_URL, OPEN_URL_SOCKET, OpenUrl, invalid, validate_url};

fn run() -> io::Result<()> {
    let mut args = std::env::args_os().skip(1);
    let url = args
        .next()
        .and_then(|s| s.into_string().ok())
        .filter(|_| args.next().is_none())
        .ok_or_else(|| invalid("usage: cch-open-url <url>"))?;
    validate_url(&url)?;
    let mut stream = UnixStream::connect(OPEN_URL_SOCKET)?;
    let limit = Duration::from_secs(5);
    stream.set_read_timeout(Some(limit))?;
    stream.set_write_timeout(Some(limit))?;
    serde_json::to_writer(&mut stream, &OpenUrl { url })?;
    stream.write_all(b"\n")?;
    let mut line = Vec::new();
    BufReader::new(stream)
        .take((MAX_URL + 1) as u64)
        .read_until(b'\n', &mut line)?;
    let response: serde_json::Value = serde_json::from_slice(&line)?;
    if response["ok"] != true {
        return Err(io::Error::other("guest daemon could not open browser tab"));
    }
    Ok(())
}

fn main() -> std::process::ExitCode {
    if run().is_ok() {
        std::process::ExitCode::SUCCESS
    } else {
        // Never echo OAuth URLs or their query strings on failure.
        eprintln!("cch-open-url: could not open the URL");
        std::process::ExitCode::FAILURE
    }
}
