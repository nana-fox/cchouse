use std::{io, num::NonZeroU64};

use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::io::{
    AsyncBufRead, AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt,
};
use url::Url;

pub const CONTROL_PORT: u32 = 1024;
pub const PTY_PORT: u32 = 1025;
pub const SSH_PORT: u32 = 1026;
pub const OPEN_URL_SOCKET: &str = "/run/cch-guestd/open-url.sock";
pub const MAX_LINE: usize = 2 * 1024 * 1024;
pub const MAX_CLIPBOARD: usize = 1024 * 1024;
pub const MAX_PASTE: usize = 64 * 1024;
pub const MAX_URL: usize = 16 * 1024;
pub const MAX_FRAME: usize = 4 * 1024 * 1024;
pub const MIN_PAUSE_TTL_SECS: u64 = 10;
/// Leaves room above the host's 600s guest exec timeout for large profile backups and restores.
pub const MAX_PAUSE_TTL_SECS: u64 = 900;
pub(crate) const IME_FOCUS_CHANGED: &str = "IME focus changed";

#[derive(Deserialize)]
pub struct Request {
    pub id: String,
    #[serde(flatten)]
    pub operation: Operation,
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum Operation {
    Ping,
    ClipboardSet {
        text: String,
    },
    PasteText {
        text: String,
    },
    OpenUrl {
        url: String,
    },
    Scroll {
        dx: i32,
        dy: i32,
    },
    DisplayScale {
        #[serde(deserialize_with = "display_scale")]
        scale: u8,
    },
    SyncTime {
        unix_secs: NonZeroU64,
    },
    DropCaches,
    ClaudeStatus,
    ImePreedit {
        text: String,
        cursor_begin: u32,
        cursor_end: u32,
        generation: u64,
    },
    ImeCommit {
        text: String,
        generation: u64,
    },
    ImeReset {
        generation: u64,
    },
    ChromiumPause {
        #[serde(default, deserialize_with = "pause_ttl")]
        ttl_secs: Option<u64>,
    },
    ChromiumResume {
        #[serde(deserialize_with = "lease_token")]
        lease_token: String,
    },
}

fn pause_ttl<'de, D: serde::Deserializer<'de>>(deserializer: D) -> Result<Option<u64>, D::Error> {
    let ttl = Option::<u64>::deserialize(deserializer)?;
    if let Some(secs) = ttl
        && !(MIN_PAUSE_TTL_SECS..=MAX_PAUSE_TTL_SECS).contains(&secs)
    {
        return Err(serde::de::Error::custom(format_args!(
            "ttl_secs must be between {MIN_PAUSE_TTL_SECS} and {MAX_PAUSE_TTL_SECS}"
        )));
    }
    Ok(ttl)
}

fn lease_token<'de, D: serde::Deserializer<'de>>(deserializer: D) -> Result<String, D::Error> {
    let token = String::deserialize(deserializer)?;
    if token.is_empty() || token.len() > 128 {
        return Err(serde::de::Error::custom("lease_token must be 1..=128 bytes"));
    }
    Ok(token)
}

impl Operation {
    pub fn validate(&self) -> io::Result<()> {
        match self {
            Operation::ImePreedit { generation: 0, .. }
            | Operation::ImeCommit { generation: 0, .. }
            | Operation::ImeReset { generation: 0 } => Err(invalid(IME_FOCUS_CHANGED)),
            Operation::ImePreedit {
                text,
                cursor_begin,
                cursor_end,
                ..
            } => validate_ime_preedit(text, *cursor_begin, *cursor_end),
            Operation::ImeCommit { text, .. } => validate_ime_commit(text),
            _ => Ok(()),
        }
    }
}

fn validate_ime_preedit(text: &str, cursor_begin: u32, cursor_end: u32) -> io::Result<()> {
    if text.len() > MAX_PASTE {
        return Err(invalid("IME preedit text exceeds 64 KiB"));
    }
    if text.contains('\0') {
        return Err(invalid("IBus cannot represent NUL in text"));
    }
    if cursor_begin > cursor_end {
        return Err(invalid("IME cursor range is inverted"));
    }
    if (cursor_end as usize) > text.chars().count() {
        return Err(invalid("IME cursor exceeds text length"));
    }
    Ok(())
}

fn validate_ime_commit(text: &str) -> io::Result<()> {
    if text.is_empty() {
        return Err(invalid("IME commit text must be non-empty"));
    }
    if text.len() > MAX_PASTE {
        return Err(invalid("IME commit text exceeds 64 KiB"));
    }
    if text.contains('\0') {
        return Err(invalid("IBus cannot represent NUL in text"));
    }
    Ok(())
}

fn display_scale<'de, D: serde::Deserializer<'de>>(deserializer: D) -> Result<u8, D::Error> {
    let scale = u8::deserialize(deserializer)?;
    match scale {
        1 | 2 => Ok(scale),
        _ => Err(serde::de::Error::custom("display scale must be 1 or 2")),
    }
}

#[derive(Serialize, Deserialize)]
pub struct OpenUrl {
    pub url: String,
}

pub fn validate_url(url: &str) -> io::Result<()> {
    if url.len() > MAX_URL
        || url.chars().any(|c| c.is_control() || c.is_whitespace())
        || !(url.starts_with("http://") || url.starts_with("https://"))
    {
        return Err(invalid("URL must use http:// or https://"));
    }
    let parsed = Url::parse(url).map_err(|_| invalid("invalid URL"))?;
    if parsed.host().is_none() {
        return Err(invalid("URL requires a host"));
    }
    Ok(())
}

pub fn invalid(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

pub async fn read_line<R: AsyncBufRead + Unpin>(
    reader: &mut R,
    line: &mut Vec<u8>,
    limit: usize,
) -> io::Result<bool> {
    line.clear();
    let count = reader
        .take((limit + 1) as u64)
        .read_until(b'\n', line)
        .await?;
    if count == 0 {
        return Ok(false);
    }
    if line.last() != Some(&b'\n') || line.len() > limit + 1 {
        return Err(invalid("NDJSON line is oversized or incomplete"));
    }
    line.pop();
    Ok(true)
}

pub fn line(value: &Value, limit: usize) -> io::Result<Vec<u8>> {
    let mut line = serde_json::to_vec(value)?;
    if line.len() > limit {
        return Err(invalid("NDJSON response exceeds the line limit"));
    }
    line.push(b'\n');
    Ok(line)
}

pub const OPEN: u8 = 0x01;
pub const DATA: u8 = 0x02;
pub const RESIZE: u8 = 0x03;
pub const EXIT: u8 = 0x04;
pub const ERROR: u8 = 0x05;

pub struct Frame {
    pub kind: u8,
    pub payload: Vec<u8>,
}

#[derive(Deserialize)]
pub struct Dimensions {
    pub cols: u16,
    pub rows: u16,
}

impl Dimensions {
    pub fn check(&self) -> io::Result<()> {
        if self.cols == 0 || self.rows == 0 {
            return Err(invalid("PTY dimensions must be nonzero"));
        }
        Ok(())
    }
}

#[derive(Deserialize)]
pub struct PtyOpen {
    #[serde(flatten)]
    pub size: Dimensions,
    #[serde(default)]
    pub cwd: Option<String>,
    #[serde(default)]
    pub cmd: Vec<String>,
}

pub async fn read_frame<R: AsyncRead + Unpin>(reader: &mut R) -> io::Result<Option<Frame>> {
    let mut kind = [0; 1];
    if reader.read(&mut kind).await? == 0 {
        return Ok(None);
    }
    let len = reader.read_u32().await? as usize;
    if len > MAX_FRAME {
        return Err(invalid("PTY frame too large"));
    }
    let mut payload = vec![0; len];
    reader.read_exact(&mut payload).await?;
    Ok(Some(Frame {
        kind: kind[0],
        payload,
    }))
}

pub async fn write_frame<W: AsyncWrite + Unpin>(
    writer: &mut W,
    kind: u8,
    payload: &[u8],
) -> io::Result<()> {
    if payload.len() > MAX_FRAME {
        return Err(invalid("PTY frame too large"));
    }
    let mut header = [kind, 0, 0, 0, 0];
    header[1..].copy_from_slice(&(payload.len() as u32).to_be_bytes());
    writer.write_all(&header).await?;
    writer.write_all(payload).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::{
        io::{BufReader, duplex},
        try_join,
    };

    #[test]
    fn display_scale_accepts_only_one_or_two() {
        for expected in [1, 2] {
            let wire = format!(r#"{{"id":"screen","op":"display_scale","scale":{expected}}}"#);
            let request: Request = serde_json::from_str(&wire).unwrap();
            assert_eq!(request.id, "screen");
            assert!(
                matches!(request.operation, Operation::DisplayScale { scale } if scale == expected)
            );
        }
        for value in ["0", "3", "-1", "1.0", "1e0", "\"2\"", "true", "null", "256"] {
            let wire = format!(r#"{{"id":"screen","op":"display_scale","scale":{value}}}"#);
            assert!(serde_json::from_str::<Request>(&wire).is_err(), "{value}");
            assert!(
                serde_json::from_value::<Request>(serde_json::from_str(&wire).unwrap()).is_err(),
                "{value}"
            );
        }
        assert!(
            serde_json::from_str::<Request>(r#"{"id":"screen","op":"display_scale"}"#).is_err()
        );
    }

    #[test]
    fn sync_time_requires_positive_integer_unix_seconds() {
        let request: Request =
            serde_json::from_str(r#"{"id":"wake","op":"sync_time","unix_secs":1796180000}"#)
                .unwrap();
        assert_eq!(request.id, "wake");
        assert!(
            matches!(request.operation, Operation::SyncTime { unix_secs }
            if unix_secs.get() == 1_796_180_000)
        );

        for value in [
            "0",
            "-1",
            "1.5",
            "1e3",
            "\"123\"",
            "true",
            "null",
            "18446744073709551616",
        ] {
            let wire = format!(r#"{{"id":"wake","op":"sync_time","unix_secs":{value}}}"#);
            assert!(serde_json::from_str::<Request>(&wire).is_err(), "{value}");
        }
        assert!(serde_json::from_str::<Request>(r#"{"id":"wake","op":"sync_time"}"#).is_err());
    }

    #[tokio::test]
    async fn ndjson_does_not_consume_the_next_message_and_caps_input() {
        let wire: &[u8] = b"abc\nnext\noverlimit\n";
        let mut reader = BufReader::with_capacity(2, wire);
        let mut line = Vec::new();
        assert!(read_line(&mut reader, &mut line, 4).await.unwrap());
        assert_eq!(&line, b"abc");
        assert!(read_line(&mut reader, &mut line, 4).await.unwrap());
        assert_eq!(&line, b"next");
        assert!(read_line(&mut reader, &mut line, 4).await.is_err());
        assert!(line.len() <= 5);
    }

    #[tokio::test]
    async fn pty_framing_survives_fragmented_io_and_rejects_excessive_lengths() {
        let (mut client, mut server) = duplex(2);
        let (_, frame) = try_join!(
            write_frame(&mut client, DATA, b"\x00\xff\x01"),
            read_frame(&mut server),
        )
        .unwrap();
        let data = frame.unwrap();
        assert_eq!(data.kind, DATA);
        assert_eq!(data.payload, [0, 255, 1]);
        let oversized = [OPEN, 0xff, 0xff, 0xff, 0xff];
        assert!(read_frame(&mut oversized.as_slice()).await.is_err());
        assert!(read_frame(&mut [EXIT, 0, 0, 0].as_slice()).await.is_err());
    }

    #[test]
    fn rejects_non_web_or_confused_urls() {
        for url in [
            "file:///etc/passwd",
            "javascript:alert(1)",
            "--incognito",
            " https://example.com",
            "https://example.com\n",
            "https://",
            "data:text/html,test",
        ] {
            assert!(validate_url(url).is_err(), "{url}");
        }
        assert!(validate_url("https://example.com/oauth?code=a%20b").is_ok());
        assert!(validate_url("http://127.0.0.1:3123/callback").is_ok());
    }

    #[test]
    fn ime_preedit_validates_utf8_size_and_scalar_cursor_bounds() {
        let empty: Request = serde_json::from_str(
            r#"{"id":"p0","op":"ime_preedit","text":"","cursor_begin":0,"cursor_end":0,"generation":1}"#,
        )
        .unwrap();
        assert!(empty.operation.validate().is_ok());

        let cjk: Request = serde_json::from_str(
            r#"{"id":"p1","op":"ime_preedit","text":"你好世界","cursor_begin":1,"cursor_end":4,"generation":1}"#,
        )
        .unwrap();
        assert!(cjk.operation.validate().is_ok());

        // Emoji scalar counts: "😀👍" is 2 scalars (8 UTF-8 bytes), "👨‍👩‍👧‍👦" is 7 scalars (25 UTF-8 bytes, 11 UTF-16 units).
        let emoji: Request = serde_json::from_str(
            r#"{"id":"p2","op":"ime_preedit","text":"😀👍","cursor_begin":0,"cursor_end":2,"generation":1}"#,
        )
        .unwrap();
        assert!(emoji.operation.validate().is_ok());

        let zwj: Request = serde_json::from_str(
            r#"{"id":"p3","op":"ime_preedit","text":"👨‍👩‍👧‍👦","cursor_begin":2,"cursor_end":7,"generation":1}"#,
        )
        .unwrap();
        assert!(zwj.operation.validate().is_ok());

        let max_text = "a".repeat(MAX_PASTE);
        assert!(validate_ime_preedit(&max_text, 0, MAX_PASTE as u32).is_ok());

        let oversized = "a".repeat(MAX_PASTE + 1);
        assert!(validate_ime_preedit(&oversized, 0, 0).is_err());

        // Inverted cursor range.
        assert!(validate_ime_preedit("你好", 2, 1).is_err());
        // Byte count (8) or UTF-16 code unit count (4) > scalar count (2).
        assert!(validate_ime_preedit("😀👍", 0, 3).is_err());
        assert!(validate_ime_preedit("😀👍", 0, 4).is_err());
        assert!(validate_ime_preedit("", 0, 1).is_err());

        for wire in [
            r#"{"id":"p","op":"ime_preedit","text":"abc","cursor_begin":-1,"cursor_end":1,"generation":1}"#,
            r#"{"id":"p","op":"ime_preedit","text":"abc","cursor_begin":0,"cursor_end":1.5,"generation":1}"#,
            r#"{"id":"p","op":"ime_preedit","text":"abc","cursor_begin":"0","cursor_end":1,"generation":1}"#,
            r#"{"id":"p","op":"ime_preedit","text":"abc","cursor_begin":0,"generation":1}"#,
            r#"{"id":"p","op":"ime_preedit","cursor_begin":0,"cursor_end":0,"generation":1}"#,
        ] {
            assert!(serde_json::from_str::<Request>(wire).is_err(), "{wire}");
        }
    }

    #[test]
    fn ime_commit_and_reset_validate_bounds() {
        let commit: Request = serde_json::from_str(
            r#"{"id":"c1","op":"ime_commit","text":"中文输入😀","generation":1}"#,
        )
        .unwrap();
        assert!(commit.operation.validate().is_ok());

        let max_text = "a".repeat(MAX_PASTE);
        assert!(validate_ime_commit(&max_text).is_ok());
        assert!(validate_ime_commit("").is_err());
        let oversized = "a".repeat(MAX_PASTE + 1);
        assert!(validate_ime_commit(&oversized).is_err());

        let empty_wire: Request =
            serde_json::from_str(r#"{"id":"c2","op":"ime_commit","text":"","generation":1}"#)
                .unwrap();
        assert!(empty_wire.operation.validate().is_err());
        assert!(
            serde_json::from_str::<Request>(r#"{"id":"c3","op":"ime_commit","generation":1}"#)
                .is_err()
        );

        let reset: Request =
            serde_json::from_str(r#"{"id":"r1","op":"ime_reset","generation":1}"#).unwrap();
        assert!(matches!(
            reset.operation,
            Operation::ImeReset { generation: 1 }
        ));
        assert!(reset.operation.validate().is_ok());
    }

    #[test]
    fn ime_rejects_zero_generation_and_embedded_nul() {
        for wire in [
            r#"{"id":"p","op":"ime_preedit","text":"ni","cursor_begin":0,"cursor_end":2,"generation":0}"#,
            r#"{"id":"c","op":"ime_commit","text":"ni","generation":0}"#,
            r#"{"id":"r","op":"ime_reset","generation":0}"#,
            r#"{"id":"p","op":"ime_preedit","text":"n\u0000i","cursor_begin":0,"cursor_end":3,"generation":1}"#,
            r#"{"id":"c","op":"ime_commit","text":"n\u0000i","generation":1}"#,
        ] {
            let request: Request = serde_json::from_str(wire).unwrap();
            assert!(request.operation.validate().is_err(), "{wire}");
        }
    }

    #[test]
    fn ime_requires_unsigned_integral_generation() {
        let maximum: Request = serde_json::from_str(
            r#"{"id":"r","op":"ime_reset","generation":18446744073709551615}"#,
        )
        .unwrap();
        assert!(matches!(
            maximum.operation,
            Operation::ImeReset {
                generation: u64::MAX
            }
        ));
        assert!(maximum.operation.validate().is_ok());

        for wire in [
            r#"{"id":"p","op":"ime_preedit","text":"ni","cursor_begin":0,"cursor_end":2}"#,
            r#"{"id":"c","op":"ime_commit","text":"ni","generation":-1}"#,
            r#"{"id":"r","op":"ime_reset","generation":1.0}"#,
            r#"{"id":"r","op":"ime_reset","generation":18446744073709551616}"#,
        ] {
            assert!(serde_json::from_str::<Request>(wire).is_err(), "{wire}");
        }
    }

    #[test]
    fn chromium_pause_and_resume_validate_arguments() {
        let default_pause: Request =
            serde_json::from_str(r#"{"id":"p1","op":"chromium_pause"}"#).unwrap();
        assert!(matches!(
            default_pause.operation,
            Operation::ChromiumPause { ttl_secs: None }
        ));

        let bounded_pause: Request =
            serde_json::from_str(r#"{"id":"p2","op":"chromium_pause","ttl_secs":120}"#).unwrap();
        assert!(matches!(
            bounded_pause.operation,
            Operation::ChromiumPause { ttl_secs: Some(120) }
        ));

        let longest_pause: Request =
            serde_json::from_str(r#"{"id":"p4","op":"chromium_pause","ttl_secs":900}"#).unwrap();
        assert!(matches!(
            longest_pause.operation,
            Operation::ChromiumPause { ttl_secs: Some(900) }
        ));

        for bad_ttl in ["0", "9", "901", "-5", "\"120\""] {
            let wire = format!(r#"{{"id":"p3","op":"chromium_pause","ttl_secs":{bad_ttl}}}"#);
            assert!(serde_json::from_str::<Request>(&wire).is_err(), "{bad_ttl}");
        }

        let resume: Request = serde_json::from_str(
            r#"{"id":"r1","op":"chromium_resume","lease_token":"deadbeef"}"#,
        )
        .unwrap();
        assert!(matches!(
            resume.operation,
            Operation::ChromiumResume { lease_token } if lease_token == "deadbeef"
        ));

        let empty_resume = r#"{"id":"r2","op":"chromium_resume","lease_token":""}"#;
        assert!(serde_json::from_str::<Request>(empty_resume).is_err());
        let oversized_token = "a".repeat(129);
        let long_resume =
            format!(r#"{{"id":"r3","op":"chromium_resume","lease_token":"{oversized_token}"}}"#);
        assert!(serde_json::from_str::<Request>(&long_resume).is_err());
    }
}
