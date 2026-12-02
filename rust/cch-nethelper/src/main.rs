use std::{
    io::{self, Read, Write},
    process::ExitCode,
};

use cch_nethelper::{
    Error, Result, UriRequest, classify_xray, probe, probe_dns, probe_exit, render,
    resolve_dial_ip, validate_json,
};
use serde::de::DeserializeOwned;
use serde_json::{Value, json};

const MAX_REQUEST: u64 = 1024 * 1024;
const USAGE: &str = "usage: cch-nethelper render|xray-config|validate|probe|probe-exit|probe-dns|xray-diagnostic|resolve-dial-ip";

fn error_json(error: &Error) -> Value {
    json!({"error_code": error.code(), "message": error.to_string()})
}

fn decode<T: DeserializeOwned>(input: &[u8]) -> Result<T> {
    // A parse error can quote credential fields. Only fixed messages leave stderr.
    serde_json::from_slice(input).map_err(|_| Error::Config("invalid request JSON"))
}

fn run() -> Result<Value> {
    let mut argv = std::env::args_os().skip(1);
    let command = argv.next();
    let command = command.as_deref().and_then(|s| s.to_str());
    if argv.next().is_some()
        || !matches!(
            command,
            Some(
                "render"
                    | "xray-config"
                    | "validate"
                    | "probe"
                    | "probe-exit"
                    | "probe-dns"
                    | "xray-diagnostic"
                    | "resolve-dial-ip"
            )
        )
    {
        return Err(Error::Config(USAGE));
    }

    let mut input = Vec::new();
    io::stdin()
        .take(MAX_REQUEST + 1)
        .read_to_end(&mut input)
        .map_err(|_| Error::Io)?;
    if input.len() as u64 > MAX_REQUEST {
        return Err(Error::Config("request too large"));
    }
    match command {
        Some("render") => render(decode(&input)?),
        Some("xray-config") => render(decode::<UriRequest>(&input)?.try_into()?),
        Some("validate") => {
            validate_json(&input)?;
            Ok(json!({"ok": true}))
        }
        Some("probe") => serde_json::to_value(probe(&decode(&input)?)?).map_err(|_| Error::Io),
        Some("probe-exit") => {
            serde_json::to_value(probe_exit(&decode(&input)?)?).map_err(|_| Error::Io)
        }
        Some("probe-dns") => {
            probe_dns(&decode(&input)?)?;
            Ok(json!({"ok": true}))
        }
        Some("resolve-dial-ip") => {
            serde_json::to_value(resolve_dial_ip(decode(&input)?)?).map_err(|_| Error::Io)
        }
        // Raw Xray logs come from a pipe. Never echo the input, even on decoding failure.
        Some("xray-diagnostic") => Ok(classify_xray(&String::from_utf8_lossy(&input))
            .as_ref()
            .map_or_else(|| json!({"ok": true}), error_json)),
        _ => Err(Error::Config(USAGE)),
    }
}

fn main() -> ExitCode {
    match run() {
        Ok(value) => {
            let mut output = io::stdout().lock();
            if serde_json::to_writer(&mut output, &value).is_err()
                || output.write_all(b"\n").is_err()
            {
                return ExitCode::FAILURE;
            }
            ExitCode::SUCCESS
        }
        Err(error) => {
            eprintln!("{}", error_json(&error));
            ExitCode::FAILURE
        }
    }
}
