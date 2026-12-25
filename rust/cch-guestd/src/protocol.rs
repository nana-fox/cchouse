use std::{collections::BTreeMap, fmt, io, num::NonZeroU64};

use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::io::{
    AsyncBufRead, AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt,
};
use url::Url;

pub const CONTROL_PORT: u32 = 1024;
pub const PTY_PORT: u32 = 1025;
pub const SSH_PORT: u32 = 1026;
pub const PLUGIN_PORT: u32 = 1028;
pub const OPEN_URL_SOCKET: &str = "/run/cch-guestd/open-url.sock";
pub const MAX_LINE: usize = 2 * 1024 * 1024;
pub const MAX_CLIPBOARD: usize = 1024 * 1024;
pub const MAX_CLIPBOARD_IMAGE: usize = 3 * 1024 * 1024;
pub const MAX_CLIPBOARD_IMAGE_CHUNK: usize = 1024 * 1024;
pub const CLIPBOARD_IMAGE_TTL_MS: u64 = 30_000;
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
    ColorScheme {
        scheme: ColorScheme,
    },
    SyncTime {
        unix_secs: NonZeroU64,
    },
    SyncGeo(SyncGeo),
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
    ChromiumPreparePoweroff,
    ChromiumPause {
        #[serde(default, deserialize_with = "pause_ttl")]
        ttl_secs: Option<u64>,
        #[serde(default)]
        for_export: bool,
    },
    ChromiumResume {
        #[serde(deserialize_with = "lease_token")]
        lease_token: String,
    },
    ShareFenceBegin {
        guestd_boot_id: String,
        #[serde(deserialize_with = "tx_id")]
        tx_id: String,
        generation: u64,
    },
    ShareFenceCommit {
        guestd_boot_id: String,
        #[serde(deserialize_with = "tx_id")]
        tx_id: String,
        generation: u64,
        expected_shares: Vec<ExpectedShare>,
    },
    SyncBinds(SyncBinds),
    ClipboardImageBegin(ClipboardImageBegin),
    ClipboardImageChunk(ClipboardImageChunk),
    ClipboardImageCommit(ClipboardImageCommit),
    ClipboardImageClear(ClipboardImageClear),
}

/// The Mac's effective light / dark appearance, mirrored into GTK and Chromium (#288).
#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum ColorScheme {
    Light,
    Dark,
}

impl ColorScheme {
    pub fn as_str(self) -> &'static str {
        match self {
            ColorScheme::Light => "light",
            ColorScheme::Dark => "dark",
        }
    }
}

#[derive(Debug, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct SyncGeo {
    pub timezone: String,
}

const MAX_IANA_TIMEZONE_LEN: usize = 64;
const MAX_IANA_SEGMENT_LEN: usize = 32;
const MAX_IANA_SEGMENTS: usize = 3;

/// Strict IANA timezone allowlist matching host and nethelper validation:
/// `^[A-Z][A-Za-z0-9_+-]{0,31}(/[A-Za-z][A-Za-z0-9_+-]{0,31}){0,2}$`, 1..=64 ASCII bytes.
pub fn is_valid_iana_timezone(value: &str) -> bool {
    if value.is_empty() || value.len() > MAX_IANA_TIMEZONE_LEN || !value.is_ascii() {
        return false;
    }
    let mut segments = 0usize;
    for (idx, segment) in value.split('/').enumerate() {
        segments += 1;
        if segments > MAX_IANA_SEGMENTS
            || segment.is_empty()
            || segment.len() > MAX_IANA_SEGMENT_LEN
        {
            return false;
        }
        let bytes = segment.as_bytes();
        let valid_first = if idx == 0 {
            bytes[0].is_ascii_uppercase()
        } else {
            bytes[0].is_ascii_alphabetic()
        };
        if !valid_first {
            return false;
        }
        if !bytes[1..]
            .iter()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'+' | b'-'))
        {
            return false;
        }
    }
    segments >= 1
}

impl SyncGeo {
    pub fn validate(&self) -> io::Result<()> {
        if !is_valid_iana_timezone(&self.timezone) {
            return Err(invalid("invalid IANA timezone"));
        }
        Ok(())
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SyncBinds {
    pub guestd_boot_id: String,
    #[serde(deserialize_with = "tx_id")]
    pub tx_id: String,
    pub generation: u64,
    pub binds: Vec<BindSpec>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BindSpec {
    pub share_name: String,
    pub host_path: String,
    pub read_only: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ClipboardImageBegin {
    pub transfer_id: String,
    pub total_bytes: usize,
    pub sha256: String,
    pub ttl_ms: Option<u64>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ClipboardImageChunk {
    pub transfer_id: String,
    pub data_base64: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ClipboardImageCommit {
    pub transfer_id: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ClipboardImageClear {}

/// One user share the host expects at `/mnt/share/<share_name>` after a fence commit.
#[derive(Clone, Debug, Default, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct ExpectedShare {
    pub share_name: String,
    /// An exact guest-visible inode, when known in advance.
    #[serde(default)]
    pub host_ino: Option<u64>,
    #[serde(default)]
    pub require_new_inode: bool,
    #[serde(default)]
    pub expected_btime_sec: Option<i64>,
    #[serde(default)]
    pub expected_btime_nsec: Option<u32>,
}

fn tx_id<'de, D: serde::Deserializer<'de>>(deserializer: D) -> Result<String, D::Error> {
    let tx = String::deserialize(deserializer)?;
    if !valid_transfer_id(&tx) {
        return Err(serde::de::Error::custom(
            "tx_id must be 1..=128 printable bytes",
        ));
    }
    Ok(tx)
}

fn valid_transfer_id(id: &str) -> bool {
    (1..=128).contains(&id.len()) && !id.chars().any(char::is_control)
}

impl ClipboardImageBegin {
    pub fn ttl(&self) -> u64 {
        self.ttl_ms.unwrap_or(CLIPBOARD_IMAGE_TTL_MS)
    }

    pub fn validate(&self) -> io::Result<()> {
        if !valid_transfer_id(&self.transfer_id)
            || !(1..=MAX_CLIPBOARD_IMAGE).contains(&self.total_bytes)
            || !(1_000..=60_000).contains(&self.ttl())
            || self.sha256.len() != 64
            || !self
                .sha256
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        {
            return Err(invalid("invalid clipboard image metadata"));
        }
        Ok(())
    }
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
        return Err(serde::de::Error::custom(
            "lease_token must be 1..=128 bytes",
        ));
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
            Operation::ShareFenceCommit {
                expected_shares, ..
            } => validate_expected_shares(expected_shares),
            Operation::SyncGeo(request) => request.validate(),
            Operation::ClipboardImageBegin(request) => request.validate(),
            _ => Ok(()),
        }
    }
}

fn validate_expected_shares(shares: &[ExpectedShare]) -> io::Result<()> {
    if shares.len() > MAX_SHARES {
        return Err(invalid("too many shares"));
    }
    let mut names = std::collections::BTreeSet::new();
    for share in shares {
        if !is_share_name(&share.share_name) {
            return Err(invalid("invalid or reserved share name"));
        }
        if !names.insert(share.share_name.as_str()) {
            return Err(invalid("duplicate share name"));
        }
        match (share.expected_btime_sec, share.expected_btime_nsec) {
            (None, None) | (Some(_), Some(0..=999_999_999)) => {}
            _ => return Err(invalid("invalid share creation time")),
        }
    }
    Ok(())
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
// The frames below are valid only in an OPEN2 session.
pub const STDERR: u8 = 0x06;
pub const STDIN_EOF: u8 = 0x07;
pub const SIGNAL: u8 = 0x08;
pub const WINDOW: u8 = 0x09;
pub const OPEN2: u8 = 0x0A;
pub const OPENED: u8 = 0x0B;

/// Input credit granted when an OPEN2 session starts, and the most the host may have in flight.
pub const INITIAL_WINDOW: u32 = 256 * 1024;
/// Consumed input is returned as credit in batches of at least this size, or when idle.
pub const WINDOW_RETURN: u32 = 64 * 1024;
/// The internal backup share. It is never a user share or a working directory.
pub const RESERVED_SHARE: &str = "__cchouse_transfer__";
pub const MAX_SHARES: usize = 256;
pub const REQUIRE_CGROUP_REAP: &str = "require_cgroup_reap";
/// Capabilities every OPEN2-aware guestd supports; `require_cgroup_reap` depends on the host.
pub const BASE_CAPS: [&str; 5] = [
    "open2",
    "pty_pipe",
    "strict_cwd",
    "window_flow",
    "share_fence",
];
/// The only environment names the host may pass through, matched exactly.
pub const ENV_ALLOWLIST: [&str; 9] = [
    "CLAUDE_CODE_ENTRYPOINT",
    "CLAUDE_AGENT_SDK_VERSION",
    "MAX_THINKING_TOKENS",
    "COLORTERM",
    "FORCE_COLOR",
    "NO_COLOR",
    "LANG",
    "LC_ALL",
    "LC_CTYPE",
];
pub const MAX_ENV_ENTRIES: usize = 16;
pub const MAX_ENV_BYTES: usize = 4096;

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

/// The `code` of an OPEN2-era ERROR frame.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ErrorCode {
    CwdUnavailable,
    Busy,
    Unsupported,
    ProtocolError,
    SpawnFailed,
    OutputIncomplete,
}

/// A refusal to start an OPEN2 session. Messages are fixed text and never echo request values.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct OpenError {
    pub code: ErrorCode,
    pub message: &'static str,
}

impl OpenError {
    pub const fn new(code: ErrorCode, message: &'static str) -> Self {
        Self { code, message }
    }

    pub fn payload(&self) -> Vec<u8> {
        serde_json::to_vec(&serde_json::json!({"code": self.code, "message": self.message}))
            .expect("fixed error payload serializes")
    }
}

fn protocol_error(message: &'static str) -> OpenError {
    OpenError::new(ErrorCode::ProtocolError, message)
}

#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum StdinMode {
    Pipe,
    Null,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum CwdSpec {
    GuestHome {},
    GuestPath {
        path: String,
    },
    HostPath {
        share_name: String,
        rel_components: Vec<String>,
        expected_guestd_boot_id: String,
        expected_share_generation: u64,
        #[serde(default)]
        same_path: bool,
    },
}

/// The first frame of a strict session. Unknown fields fail closed, before any fork.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Open2 {
    pub cols: u16,
    pub rows: u16,
    pub cmd: Vec<String>,
    pub tty: bool,
    #[serde(default, deserialize_with = "stdin_mode")]
    pub stdin: Option<StdinMode>,
    pub cwd: CwdSpec,
    pub required_caps: Vec<String>,
    #[serde(default, deserialize_with = "environment")]
    pub env: BTreeMap<String, String>,
}

fn stdin_mode<'de, D: serde::Deserializer<'de>>(input: D) -> Result<Option<StdinMode>, D::Error> {
    StdinMode::deserialize(input).map(Some)
}

fn environment<'de, D: serde::Deserializer<'de>>(
    input: D,
) -> Result<BTreeMap<String, String>, D::Error> {
    struct Environment;

    impl<'de> serde::de::Visitor<'de> for Environment {
        type Value = BTreeMap<String, String>;

        fn expecting(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
            out.write_str("an environment object with unique variable names")
        }

        fn visit_map<A: serde::de::MapAccess<'de>>(
            self,
            mut map: A,
        ) -> Result<Self::Value, A::Error> {
            let mut env = BTreeMap::new();
            while let Some((key, value)) = map.next_entry()? {
                if env.insert(key, value).is_some() {
                    return Err(serde::de::Error::custom("duplicate environment variable"));
                }
            }
            validate_env(&env).map_err(|error| serde::de::Error::custom(error.message))?;
            Ok(env)
        }
    }

    input.deserialize_map(Environment)
}

impl Open2 {
    pub fn parse(payload: &[u8]) -> Result<Self, OpenError> {
        // serde messages can quote request values, so they are never forwarded.
        serde_json::from_slice(payload).map_err(|_| protocol_error("invalid OPEN2 request"))
    }

    /// Checks everything that does not depend on the guest's share state.
    pub fn validate(&self, supported_caps: &[&str]) -> Result<(), OpenError> {
        if self
            .required_caps
            .iter()
            .any(|cap| !supported_caps.contains(&cap.as_str()))
        {
            return Err(OpenError::new(
                ErrorCode::Unsupported,
                "a required capability is unavailable",
            ));
        }
        if self.tty {
            Dimensions {
                cols: self.cols,
                rows: self.rows,
            }
            .check()
            .map_err(|_| protocol_error("PTY dimensions must be nonzero"))?;
            if self.stdin.is_some() {
                return Err(protocol_error("stdin mode applies only without a PTY"));
            }
        } else if self.cmd.is_empty() {
            return Err(protocol_error("a command is required without a PTY"));
        }
        if self.cmd.first().is_some_and(|program| program.is_empty())
            || self.cmd.iter().any(|arg| arg.contains('\0'))
        {
            return Err(protocol_error("invalid command"));
        }
        self.cwd.validate()
    }

    pub fn stdin_mode(&self) -> StdinMode {
        self.stdin.unwrap_or(StdinMode::Pipe)
    }
}

pub fn validate_env(env: &BTreeMap<String, String>) -> Result<(), OpenError> {
    if env.len() > MAX_ENV_ENTRIES {
        return Err(protocol_error("too many environment variables"));
    }
    let mut bytes = 0usize;
    for (key, value) in env {
        if !ENV_ALLOWLIST.contains(&key.as_str()) || value.contains('\0') {
            return Err(protocol_error("environment variable not allowed"));
        }
        bytes = bytes.saturating_add(key.len()).saturating_add(value.len());
    }
    if bytes > MAX_ENV_BYTES {
        return Err(protocol_error("environment exceeds 4 KiB"));
    }
    Ok(())
}

/// A share name or relative path component: one real name, never empty, `.`, `..`, or NUL.
pub fn is_component(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 255
        && name != "."
        && name != ".."
        && !name.contains(['/', '\0'])
}

pub fn is_share_name(name: &str) -> bool {
    is_component(name) && name != RESERVED_SHARE
}

impl CwdSpec {
    fn validate(&self) -> Result<(), OpenError> {
        let unavailable = |message| Err(OpenError::new(ErrorCode::CwdUnavailable, message));
        match self {
            CwdSpec::GuestHome {} => Ok(()),
            CwdSpec::GuestPath { path } => {
                if !path.starts_with('/') || path.contains('\0') {
                    return Err(protocol_error("guest_path must be absolute"));
                }
                if path.split('/').any(|part| part == RESERVED_SHARE) {
                    return unavailable("the internal transfer share is not a working directory");
                }
                Ok(())
            }
            CwdSpec::HostPath {
                share_name,
                rel_components,
                expected_guestd_boot_id,
                ..
            } => {
                if share_name == RESERVED_SHARE {
                    return unavailable("the internal transfer share is not a working directory");
                }
                if rel_components.iter().any(|part| part == RESERVED_SHARE) {
                    return unavailable("the internal transfer share is not a working directory");
                }
                if !is_share_name(share_name)
                    || !rel_components.iter().all(|part| is_component(part))
                    || expected_guestd_boot_id.is_empty()
                {
                    return Err(protocol_error("invalid host_path"));
                }
                Ok(())
            }
        }
    }
}

#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq)]
pub enum SignalName {
    #[serde(rename = "INT")]
    Int,
    #[serde(rename = "TERM")]
    Term,
    #[serde(rename = "HUP")]
    Hup,
    #[serde(rename = "QUIT")]
    Quit,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SignalRequest {
    pub sig: SignalName,
}

pub async fn read_frame<R: AsyncRead + Unpin>(reader: &mut R) -> io::Result<Option<Frame>> {
    read_frame_with_limit(reader, MAX_FRAME).await
}

pub(crate) async fn read_frame_with_limit<R: AsyncRead + Unpin>(
    reader: &mut R,
    limit: usize,
) -> io::Result<Option<Frame>> {
    let Some(kind) = read_frame_kind(reader).await? else {
        return Ok(None);
    };
    read_frame_payload(reader, limit)
        .await
        .map(|payload| Some(Frame { kind, payload }))
}

pub(crate) async fn read_frame_kind<R: AsyncRead + Unpin>(
    reader: &mut R,
) -> io::Result<Option<u8>> {
    let mut kind = [0; 1];
    Ok((reader.read(&mut kind).await? != 0).then_some(kind[0]))
}

pub(crate) async fn read_frame_payload<R: AsyncRead + Unpin>(
    reader: &mut R,
    limit: usize,
) -> io::Result<Vec<u8>> {
    let len = reader.read_u32().await? as usize;
    if len > limit {
        return Err(invalid("PTY frame too large"));
    }
    let mut payload = vec![0; len];
    reader.read_exact(&mut payload).await?;
    Ok(payload)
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
    use serde_json::json;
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
    fn color_scheme_accepts_only_light_or_dark() {
        for (wire, expected) in [("light", ColorScheme::Light), ("dark", ColorScheme::Dark)] {
            let request: Request = serde_json::from_str(&format!(
                r#"{{"id":"look","op":"color_scheme","scheme":"{wire}"}}"#
            ))
            .unwrap();
            assert_eq!(request.id, "look");
            assert!(
                matches!(request.operation, Operation::ColorScheme { scheme } if scheme == expected)
            );
            assert_eq!(expected.as_str(), wire);
        }
        for value in [
            "\"Dark\"",
            "\"auto\"",
            "\"\"",
            "\"prefer-dark\"",
            "1",
            "true",
            "null",
        ] {
            let wire = format!(r#"{{"id":"look","op":"color_scheme","scheme":{value}}}"#);
            assert!(serde_json::from_str::<Request>(&wire).is_err(), "{value}");
        }
        assert!(serde_json::from_str::<Request>(r#"{"id":"look","op":"color_scheme"}"#).is_err());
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
        let power: Request = serde_json::from_str(r#"{"id":"s","op":"chromium_prepare_poweroff"}"#).unwrap();
        assert!(power.operation.validate().is_ok());
        let default_pause: Request =
            serde_json::from_str(r#"{"id":"p1","op":"chromium_pause"}"#).unwrap();
        assert!(matches!(
            default_pause.operation,
            Operation::ChromiumPause { ttl_secs: None, for_export: false }
        ));

        let bounded_pause: Request =
            serde_json::from_str(r#"{"id":"p2","op":"chromium_pause","ttl_secs":120,"for_export":true}"#).unwrap();
        assert!(matches!(
            bounded_pause.operation,
            Operation::ChromiumPause {
                ttl_secs: Some(120), for_export: true
            }
        ));

        let longest_pause: Request =
            serde_json::from_str(r#"{"id":"p4","op":"chromium_pause","ttl_secs":900}"#).unwrap();
        assert!(matches!(
            longest_pause.operation,
            Operation::ChromiumPause {
                ttl_secs: Some(900), for_export: false
            }
        ));

        for bad_ttl in ["0", "9", "901", "-5", "\"120\""] {
            let wire = format!(r#"{{"id":"p3","op":"chromium_pause","ttl_secs":{bad_ttl}}}"#);
            assert!(serde_json::from_str::<Request>(&wire).is_err(), "{bad_ttl}");
        }

        let resume: Request =
            serde_json::from_str(r#"{"id":"r1","op":"chromium_resume","lease_token":"deadbeef"}"#)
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

    const CAPS: [&str; 5] = BASE_CAPS;

    #[test]
    fn stage_two_control_operations_accept_only_their_documented_fields() {
        let cases = [
            json!({"op":"sync_binds","guestd_boot_id":"boot","tx_id":"tx","generation":1,
                "binds":[{"share_name":"repo","host_path":"/Users/example/repo","read_only":true}]}),
            json!({"op":"clipboard_image_begin","transfer_id":"png","total_bytes":8,"sha256":"0".repeat(64)}),
            json!({"op":"clipboard_image_chunk","transfer_id":"png","data_base64":"iVBORw0KGgo="}),
            json!({"op":"clipboard_image_commit","transfer_id":"png"}),
            json!({"op":"clipboard_image_clear"}),
        ];
        for mut message in cases {
            message["id"] = json!("control");
            let request: Request = serde_json::from_value(message.clone()).unwrap();
            request.operation.validate().unwrap();
            message["unexpected"] = json!(true);
            assert!(serde_json::from_value::<Request>(message).is_err());
        }
    }

    #[test]
    fn open2_accepts_an_explicit_same_path_request() {
        assert!(
            check(&open2(json!({"cwd": {
                "kind": "host_path", "share_name": "repo", "rel_components": [],
                "expected_guestd_boot_id": "boot", "expected_share_generation": 1,
                "same_path": true
            }})))
            .is_ok()
        );
    }

    #[test]
    fn clipboard_image_begin_validates_size_digest_id_and_ttl() {
        let good = json!({
            "id": "request", "op": "clipboard_image_begin", "transfer_id": "png",
            "total_bytes": MAX_CLIPBOARD_IMAGE, "sha256": "a".repeat(64), "ttl_ms": 60_000,
        });
        for (key, value) in [
            ("total_bytes", json!(0)),
            ("total_bytes", json!(MAX_CLIPBOARD_IMAGE + 1)),
            ("sha256", json!("A".repeat(64))),
            ("sha256", json!("a".repeat(63))),
            ("transfer_id", json!("")),
            ("transfer_id", json!("x".repeat(129))),
            ("transfer_id", json!("png\n")),
            ("ttl_ms", json!(999)),
            ("ttl_ms", json!(60_001)),
        ] {
            let mut bad = good.clone();
            bad[key] = value;
            assert!(
                serde_json::from_value::<Request>(bad)
                    .unwrap()
                    .operation
                    .validate()
                    .is_err()
            );
        }
        assert!(
            serde_json::from_value::<Request>(good)
                .unwrap()
                .operation
                .validate()
                .is_ok()
        );
    }

    fn open2(extra: Value) -> Value {
        let mut base = json!({
            "cols": 80, "rows": 24, "cmd": ["claude", "-p", "hi"], "tty": false,
            "cwd": {"kind": "guest_home"}, "required_caps": ["open2"],
        });
        for (key, value) in extra.as_object().unwrap() {
            base[key] = value.clone();
        }
        base
    }

    fn check(value: &Value) -> Result<Open2, OpenError> {
        let open = Open2::parse(&serde_json::to_vec(value).unwrap())?;
        open.validate(&CAPS)?;
        Ok(open)
    }

    fn code(value: Value) -> ErrorCode {
        check(&open2(value)).unwrap_err().code
    }

    #[test]
    fn open2_accepts_each_cwd_kind_and_defaults_stdin_to_pipe() {
        let open = check(&open2(json!({}))).unwrap();
        assert_eq!(open.stdin_mode(), StdinMode::Pipe);
        assert_eq!(open.cwd, CwdSpec::GuestHome {});
        let open = check(&open2(json!({"stdin": "null", "cols": 0, "rows": 0}))).unwrap();
        assert_eq!(open.stdin_mode(), StdinMode::Null);
        let open = check(&open2(
            json!({"cwd": {"kind": "guest_path", "path": "/srv/x"}}),
        ))
        .unwrap();
        assert_eq!(
            open.cwd,
            CwdSpec::GuestPath {
                path: "/srv/x".into()
            }
        );
        let open = check(&open2(json!({"cwd": {
            "kind": "host_path", "share_name": "repo", "rel_components": ["a", "b c"],
            "expected_guestd_boot_id": "0123", "expected_share_generation": 7,
        }})))
        .unwrap();
        assert!(matches!(
            open.cwd,
            CwdSpec::HostPath {
                expected_share_generation: 7,
                same_path: false,
                ..
            }
        ));
        let open = check(&open2(
            json!({"tty": true, "cmd": [], "cols": 10, "rows": 5}),
        ))
        .unwrap();
        assert!(open.tty && open.cmd.is_empty());
    }

    #[test]
    fn open2_rejects_unknown_or_malformed_fields_as_protocol_errors() {
        assert_eq!(code(json!({"stdin": null})), ErrorCode::ProtocolError);
        let duplicate_env = br#"{
            "cols":0,"rows":0,"cmd":["true"],"tty":false,
            "cwd":{"kind":"guest_home"},"required_caps":[],
            "env":{"LANG":"\u0000","LANG":"C"}
        }"#;
        assert_eq!(
            Open2::parse(duplicate_env).unwrap_err().code,
            ErrorCode::ProtocolError
        );
        for bad in [
            open2(json!({"attach": true})),
            open2(json!({"cwd": {"kind": "guest_home", "path": "/"}})),
            open2(json!({"cwd": {"kind": "elsewhere"}})),
            open2(json!({"cwd": {
                "kind": "host_path", "share_name": "repo", "rel_components": [],
                "expected_guestd_boot_id": "b", "expected_share_generation": 1, "follow": true,
            }})),
            open2(
                json!({"cwd": {"kind": "host_path", "share_name": "repo", "rel_components": []}}),
            ),
            open2(json!({"stdin": "tty"})),
            open2(json!({"tty": "no"})),
            json!({"cols": 80, "rows": 24, "cmd": ["x"], "tty": false, "cwd": {"kind": "guest_home"}}),
        ] {
            let error = check(&bad).unwrap_err();
            assert_eq!(error.code, ErrorCode::ProtocolError, "{bad}");
        }
        assert!(Open2::parse(b"{not json").is_err());
    }

    #[test]
    fn open2_requires_supported_caps_before_anything_else() {
        assert_eq!(
            code(json!({"required_caps": ["open2", "teleport"]})),
            ErrorCode::Unsupported
        );
        assert_eq!(
            code(json!({"required_caps": [REQUIRE_CGROUP_REAP]})),
            ErrorCode::Unsupported
        );
        let open = Open2::parse(
            &serde_json::to_vec(&open2(json!({
                "required_caps": [REQUIRE_CGROUP_REAP]
            })))
            .unwrap(),
        )
        .unwrap();
        assert!(open.validate(&["open2", REQUIRE_CGROUP_REAP]).is_ok());
        // Capability errors win even when the request is otherwise malformed.
        assert_eq!(
            code(json!({"required_caps": ["x"], "cmd": []})),
            ErrorCode::Unsupported
        );
    }

    #[test]
    fn open2_mode_rules() {
        assert_eq!(code(json!({"cmd": []})), ErrorCode::ProtocolError);
        assert_eq!(code(json!({"cmd": [""]})), ErrorCode::ProtocolError);
        assert_eq!(
            code(json!({"cmd": ["sh", "a\u{0}b"]})),
            ErrorCode::ProtocolError
        );
        assert_eq!(
            code(json!({"tty": true, "cols": 0})),
            ErrorCode::ProtocolError
        );
        assert_eq!(
            code(json!({"tty": true, "rows": 0})),
            ErrorCode::ProtocolError
        );
        assert_eq!(
            code(json!({"tty": true, "stdin": "pipe"})),
            ErrorCode::ProtocolError
        );
        assert_eq!(
            code(json!({"tty": true, "stdin": "null"})),
            ErrorCode::ProtocolError
        );
    }

    #[test]
    fn open2_env_is_an_exact_bounded_allowlist_that_never_echoes_values() {
        let secret = "fixture-untrusted-env-value";
        let ok = check(&open2(
            json!({"env": {"LANG": "en_US.UTF-8", "COLORTERM": "truecolor"}}),
        ));
        assert!(ok.is_ok());
        for env in [
            json!({"ANTHROPIC_API_KEY": secret}),
            json!({"CLAUDE_CODE_OAUTH_TOKEN": secret}),
            json!({"HTTPS_PROXY": secret}),
            json!({"PATH": secret}),
            json!({"HOME": secret}),
            json!({"TERM": secret}),
            json!({"lang": secret}),
            json!({"LANG ": secret}),
            json!({"LANG=x": secret}),
            json!({"LANG": format!("{secret}\u{0}")}),
            json!({"NODE_OPTIONS": secret}),
            json!({"LD_PRELOAD": secret}),
        ] {
            let error = check(&open2(json!({"env": env}))).unwrap_err();
            assert_eq!(error.code, ErrorCode::ProtocolError, "{env}");
            let payload = String::from_utf8(error.payload()).unwrap();
            assert!(
                !payload.contains(secret) && !payload.contains("ANTHROPIC"),
                "{payload}"
            );
        }
        let big = "x".repeat(MAX_ENV_BYTES);
        assert_eq!(
            code(json!({"env": {"LANG": big}})),
            ErrorCode::ProtocolError
        );
        let fits = "x".repeat(MAX_ENV_BYTES - "LANG".len());
        assert!(check(&open2(json!({"env": {"LANG": fits}}))).is_ok());
        let mut many = BTreeMap::new();
        for _ in 0..=MAX_ENV_ENTRIES {
            many.insert(format!("K{}", many.len()), String::new());
        }
        assert!(validate_env(&many).is_err());
    }

    #[test]
    fn open2_cwd_rejects_traversal_reserved_share_and_relative_guest_paths() {
        let host = |share: &str, parts: Value| {
            json!({"cwd": {
                "kind": "host_path", "share_name": share, "rel_components": parts,
                "expected_guestd_boot_id": "b", "expected_share_generation": 1,
            }})
        };
        assert_eq!(
            code(host(RESERVED_SHARE, json!([]))),
            ErrorCode::CwdUnavailable
        );
        for (share, parts) in [
            ("", json!([])),
            (".", json!([])),
            ("..", json!([])),
            ("a/b", json!([])),
            ("a\u{0}", json!([])),
            ("repo", json!([""])),
            ("repo", json!(["."])),
            ("repo", json!([".."])),
            ("repo", json!(["a/b"])),
            ("repo", json!(["/etc"])),
            ("repo", json!(["a\u{0}"])),
        ] {
            assert_eq!(
                code(host(share, parts.clone())),
                ErrorCode::ProtocolError,
                "{share} {parts}"
            );
        }
        let guest = |path: &str| json!({"cwd": {"kind": "guest_path", "path": path}});
        assert_eq!(code(guest("relative")), ErrorCode::ProtocolError);
        assert_eq!(code(guest("")), ErrorCode::ProtocolError);
        assert_eq!(code(guest("/a\u{0}")), ErrorCode::ProtocolError);
        assert_eq!(
            code(guest("/mnt/share/__cchouse_transfer__/x")),
            ErrorCode::CwdUnavailable
        );
    }

    #[test]
    fn signal_frames_accept_only_the_gentle_allowlist() {
        for (wire, sig) in [
            ("INT", SignalName::Int),
            ("TERM", SignalName::Term),
            ("HUP", SignalName::Hup),
            ("QUIT", SignalName::Quit),
        ] {
            let request: SignalRequest = serde_json::from_value(json!({"sig": wire})).unwrap();
            assert_eq!(request.sig, sig);
        }
        for bad in [
            json!({"sig": "KILL"}),
            json!({"sig": "int"}),
            json!({"sig": 2}),
            json!({"sig": "INT", "pid": 1}),
            json!({}),
        ] {
            assert!(serde_json::from_value::<SignalRequest>(bad).is_err());
        }
    }

    #[test]
    fn share_fence_requests_validate_names_and_transactions() {
        let begin: Request = serde_json::from_value(json!({
            "id": "1", "op": "share_fence_begin", "guestd_boot_id": "b", "tx_id": "t-1", "generation": 4,
        }))
        .unwrap();
        assert!(matches!(
            begin.operation,
            Operation::ShareFenceBegin { generation: 4, .. }
        ));
        let commit = |shares: Value| {
            serde_json::from_value::<Request>(json!({
                "id": "2", "op": "share_fence_commit", "guestd_boot_id": "b", "tx_id": "t-1",
                "generation": 4, "expected_shares": shares,
            }))
        };
        let ok =
            commit(json!([{"share_name": "repo", "host_ino": 9}, {"share_name": "w"}])).unwrap();
        assert!(ok.operation.validate().is_ok());
        let ok = commit(json!([{"share_name": "repo", "require_new_inode": true,
            "expected_btime_sec": -1, "expected_btime_nsec": 999_999_999}]))
        .unwrap();
        assert!(ok.operation.validate().is_ok());
        for shares in [
            json!([{"share_name": RESERVED_SHARE}]),
            json!([{"share_name": ""}]),
            json!([{"share_name": ".."}]),
            json!([{"share_name": "a/b"}]),
            json!([{"share_name": "a"}, {"share_name": "a"}]),
            json!([{"share_name": "repo", "expected_btime_sec": 12}]),
            json!([{"share_name": "repo", "expected_btime_nsec": 34}]),
            json!([{"share_name": "repo", "expected_btime_sec": 12, "expected_btime_nsec": 1_000_000_000}]),
        ] {
            assert!(
                commit(shares.clone())
                    .unwrap()
                    .operation
                    .validate()
                    .is_err(),
                "{shares}"
            );
        }
        assert!(commit(json!([{"share_name": "a", "extra": 1}])).is_err());
        assert!(commit(json!(["a"])).is_err());
        for tx in [json!(""), json!("a\nb"), json!("x".repeat(129)), json!(7)] {
            let wire = json!({"id": "3", "op": "share_fence_begin", "guestd_boot_id": "b",
                "tx_id": tx, "generation": 1});
            assert!(serde_json::from_value::<Request>(wire).is_err());
        }
    }

    #[test]
    fn sync_geo_enforces_strict_iana_allowlist_and_denies_unknown_fields() {
        for tz in [
            "Etc/UTC",
            "UTC",
            "Asia/Tokyo",
            "Europe/Istanbul",
            "America/Los_Angeles",
            "America/Argentina/Buenos_Aires",
            "America/Port-au-Prince",
            "Etc/GMT+8",
            "Etc/GMT-14",
        ] {
            let request: Request = serde_json::from_value(json!({
                "id": "9",
                "op": "sync_geo",
                "timezone": tz,
            }))
            .unwrap();
            assert!(
                request.operation.validate().is_ok(),
                "expected valid timezone: {tz}"
            );
            assert!(matches!(
                request.operation,
                Operation::SyncGeo(SyncGeo { ref timezone }) if timezone == tz
            ));
        }

        // Reject unknown fields and wrong types at deserialization time.
        assert!(serde_json::from_value::<Request>(json!({
            "id": "9",
            "op": "sync_geo",
            "timezone": "Etc/UTC",
            "extra": true,
        }))
        .is_err());
        assert!(serde_json::from_value::<Request>(json!({
            "id": "9",
            "op": "sync_geo",
            "timezone": 123,
        }))
        .is_err());
        assert!(serde_json::from_value::<Request>(json!({
            "id": "9",
            "op": "sync_geo",
        }))
        .is_err());

        // Reject path traversal, absolute paths, control chars, non-zone files, overly deep/long names.
        for bad in [
            "",
            "/Etc/UTC",
            "Etc/UTC/",
            "Etc//UTC",
            "../etc/passwd",
            "Asia/../Etc/UTC",
            "Asia/.",
            "Asia/..",
            "Asia/Tokyo\n",
            "Asia/Tokyo\0",
            "Asia/Tokyo ",
            "posix/Asia/Tokyo",
            "right/UTC",
            "localtime",
            "zone.tab",
            "+VERSION",
            "America/Argentina/Buenos_Aires/Extra",
            "Asia/東京",
            &format!("Asia/{}", "a".repeat(33)),
            &format!("A/{}/{}", "b".repeat(32), "c".repeat(32)),
        ] {
            let request: Request = serde_json::from_value(json!({
                "id": "9",
                "op": "sync_geo",
                "timezone": bad,
            }))
            .unwrap();
            assert!(
                request.operation.validate().is_err(),
                "expected invalid timezone to be rejected: {bad:?}"
            );
        }
    }
}
