#[cfg(test)]
pub(super) fn vector(name: &str) -> &'static str {
    // Only remove the name and delimiter. Keep the original LF and JSON bytes.
    let mut frames = std::collections::BTreeMap::new();
    for row in include_str!("../../../../../docs/contracts/desktop-wire.tsv").split_inclusive('\n')
    {
        let (key, frame) = row.split_once('\t').unwrap();
        assert!(!key.is_empty() && frame.ends_with('\n') && !row.contains('\r'));
        assert!(frames.insert(key, frame).is_none(), "duplicate {key}");
    }
    frames[name]
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value, json};

    // Control strips exactly one LF before passing the bytes to parse.
    fn payload(name: &str) -> &'static str {
        vector(name).strip_suffix('\n').unwrap()
    }

    #[test]
    fn shared_request_vectors_and_strict_bounds() {
        for name in ["hello", "policy", "package"] {
            assert!(parse(payload(name).as_bytes()).is_ok(), "{name}");
        }
        for name in [
            "hello_duplicate_id",
            "package_exponent",
            "policy_equivalent",
        ] {
            assert!(parse(payload(name).as_bytes()).is_err(), "{name}");
        }
        let hello = payload("hello");
        for bad in [
            hello.replace("\"id\":\"1\"", "\"id\":\"1\",\"unexpected\":0"),
            hello.replace("\"desktop_oauth\"", "\"desktop_state\""),
            hello.replace("\"desktop_oauth\"", "null"),
            hello.replace("\"id\":\"1\"", "\"id\":\"1!\""),
            payload("package").replace("\"index_serial\":1", "\"index_serial\":9007199254740992"),
        ] {
            assert!(parse(bad.as_bytes()).is_err());
        }
        let mut padded = format!("{hello:>65535}");
        assert_eq!(padded.len() + 1, 65_536);
        assert!(parse(padded.as_bytes()).is_ok());
        padded.push(' ');
        assert!(parse(padded.as_bytes()).is_err());
    }

    #[tokio::test]
    async fn old_boot_is_rejected_and_unavailable_oauth_is_not_negotiated() {
        use super::super::{ChromiumPauseController, Connection, GuestUser, Runtime, Supervisor};
        use std::{path::PathBuf, sync::Arc};

        let hello = payload("hello").as_bytes();
        let boot = parse(hello).unwrap().guestd_boot_id;
        let user = Arc::new(GuestUser::current(PathBuf::from("/nonexistent")));
        let chromium = ChromiumPauseController::new(Arc::clone(&user));
        let runtime = Runtime::new(
            user,
            boot.clone(),
            true,
            Arc::new(Supervisor::new(boot, None)),
            chromium,
        );
        let mut ping = json!({"id":"0","ok":true,"capabilities":[]});
        runtime.ping(&mut ping);
        assert_eq!(
            ping,
            serde_json::from_str::<Value>(vector("ping_control_only")).unwrap()
        );
        let connection = Connection::new(runtime).unwrap();
        let (stale, _) = connection
            .request("1", payload("hello_old_boot").as_bytes(), false)
            .await;
        assert_eq!(stale["code"], "stale_generation");
        let (reply, _) = connection.request("1", hello, false).await;
        assert_eq!(
            reply,
            serde_json::from_str::<Value>(vector("hello_no_oauth")).unwrap()
        );
        let invalid = payload("hello").replace(r#""id":"1""#, r#""id":"22","unexpected":0"#);
        let (error, _) = connection.request("22", invalid.as_bytes(), false).await;
        assert_eq!(
            error,
            serde_json::from_str::<Value>(vector("error")).unwrap()
        );
    }

    #[test]
    fn revocation_comparison() {
        #[derive(Deserialize)]
        struct Versions {
            equal: [String; 2],
            ascending: [String; 4],
        }
        let versions: Versions = serde_json::from_str(vector("versions")).unwrap();
        let [left, right] = versions.equal;
        assert!(super::super::revoked_version(&[left], &right));
        for pair in versions.ascending.windows(2) {
            assert_eq!(
                super::super::compare(&pair[0], &pair[1]),
                Some(Ordering::Less)
            );
        }
    }

    #[test]
    fn revocation_count_is_independent_of_byte_budget() {
        let mut policy: Value = serde_json::from_str(vector("policy")).unwrap();
        for count in [256, 257] {
            policy["revoked"] = Value::Array(
                (0..count)
                    .map(|i| json!({"app_id":APP, "app_version":i.to_string()}))
                    .collect(),
            );
            let bytes = serde_json::to_vec(&policy).unwrap();
            assert!(bytes.len() < MAX_POLICY);
            assert_eq!(parse(&bytes).is_ok(), count == 256);
        }
    }

    #[test]
    fn full_revocation_frame_matches_the_frozen_contract() {
        use std::{
            io::Write,
            process::{Command, Stdio},
        };

        let frame = payload("policy_full");
        assert_eq!(MAX_POLICY, 44_685);
        assert_eq!(frame.len() + 1, 44_685);
        let Operation::Policy { revoked, .. } = parse(frame.as_bytes()).unwrap().op else {
            panic!("expected policy");
        };
        assert_eq!(revoked.len(), 256);
        let extra = frame.replace(
            "]}",
            r#",{"app_id":"claude-desktop","app_version":"257"}]}"#,
        );
        assert!(parse(extra.as_bytes()).is_err());

        let mut sha = Command::new("/usr/bin/sha256sum")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        sha.stdin
            .take()
            .unwrap()
            .write_all(vector("policy_full").as_bytes())
            .unwrap();
        assert!(
            String::from_utf8(sha.wait_with_output().unwrap().stdout)
                .unwrap()
                .starts_with("20e1c498e3fb836c30b8ee2c2a9b91ac0ce6cc7a10baef8fd67f788e19895629 ")
        );
    }
}
use std::{cmp::Ordering, collections::BTreeSet};

use serde::{Deserialize, Deserializer, Serialize};

pub(super) const APP: &str = "claude-desktop";
pub(super) const MAX_FRAME: usize = 65_536;
const MAX_POLICY: usize = 44_685;
pub(super) const MAX_SERIAL: u64 = 9_007_199_254_740_991;
pub(super) const INVALID: &str = "invalid_request";

#[derive(Debug, Deserialize)]
pub(super) struct Request {
    pub id: String,
    pub guestd_boot_id: String,
    pub client_session_id: String,
    #[serde(default, deserialize_with = "present")]
    pub session_generation: Option<u64>,
    #[serde(flatten)]
    pub op: Operation,
}

#[derive(Debug, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
pub(super) enum Operation {
    #[serde(rename = "desktop_hello")]
    Hello { events: Vec<Event> },
    #[serde(rename = "desktop_status")]
    Status {
        #[serde(default, deserialize_with = "present")]
        job_id: Option<String>,
        #[serde(default, deserialize_with = "present")]
        lease_id: Option<String>,
    },
    #[serde(rename = "desktop_policy")]
    Policy {
        policy_generation: u64,
        allow_launch: bool,
        allow_install: bool,
        revoked: Vec<Revocation>,
    },
    #[serde(rename = "desktop_launch")]
    Launch {
        app_id: AppId,
        policy_generation: u64,
    },
    #[serde(rename = "desktop_exit")]
    Exit { app_id: AppId, instance_id: String },
    #[serde(rename = "desktop_activate")]
    Activate {
        focus_id: String,
        target: Target,
        #[serde(default, deserialize_with = "present")]
        app_id: Option<AppId>,
        #[serde(default, deserialize_with = "present")]
        instance_id: Option<String>,
        #[serde(default, deserialize_with = "present")]
        policy_generation: Option<u64>,
    },
    #[serde(rename = "desktop_quiesce")]
    Quiesce { lease_id: String, purpose: Purpose },
    #[serde(rename = "desktop_package")]
    Package {
        job_id: String,
        lease_id: String,
        kind: Kind,
        app_id: AppId,
        #[serde(default, deserialize_with = "present")]
        policy_generation: Option<u64>,
        #[serde(default, deserialize_with = "present")]
        app_version: Option<String>,
        #[serde(default, deserialize_with = "present")]
        manifest_sha256: Option<String>,
        #[serde(default, deserialize_with = "present")]
        index_serial: Option<u64>,
        #[serde(default, deserialize_with = "present")]
        index_payload_sha256: Option<String>,
        #[serde(default, deserialize_with = "present")]
        expires_at: Option<String>,
    },
    #[serde(rename = "desktop_release")]
    Release { lease_id: String },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum Event {
    #[serde(rename = "desktop_state")]
    State,
    #[serde(rename = "desktop_focus")]
    Focus,
    #[serde(rename = "desktop_job")]
    Job,
    #[serde(rename = "desktop_quiesced")]
    Quiesced,
    #[serde(rename = "desktop_oauth")]
    Oauth,
}

#[derive(Debug, Deserialize)]
pub(super) enum AppId {
    #[serde(rename = "claude-desktop")]
    ClaudeDesktop,
}

#[derive(Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum Target {
    Browser,
    App,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum Purpose {
    Backup,
    Package,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum Kind {
    Install,
    Upgrade,
    Uninstall,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Revocation {
    pub app_id: AppId,
    pub app_version: String,
}

fn present<'de, D: Deserializer<'de>, T: Deserialize<'de>>(
    input: D,
) -> Result<Option<T>, D::Error> {
    T::deserialize(input).map(Some)
}

pub(super) fn hex(value: &str, width: usize) -> bool {
    value.len() == width
        && value
            .bytes()
            .all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
}

pub(super) fn request_id(value: &str) -> bool {
    (1..=128).contains(&value.len())
        && value
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_'))
}

pub(super) fn parse(bytes: &[u8]) -> Result<Request, &'static str> {
    if bytes.len() >= MAX_FRAME {
        return Err(INVALID);
    }
    let request: Request = serde_json::from_slice(bytes).map_err(|_| INVALID)?;
    let id = |value: &str| hex(value, 32);
    let digest = |value: &str| hex(value, 64);
    let serial = |value| (1..=MAX_SERIAL).contains(&value);
    if !request_id(&request.id) || !id(&request.guestd_boot_id) || !id(&request.client_session_id) {
        return Err(INVALID);
    }
    if matches!(request.op, Operation::Hello { .. }) {
        if request.session_generation.is_some() {
            return Err(INVALID);
        }
    } else if request
        .session_generation
        .is_none_or(|value| value > MAX_SERIAL)
    {
        return Err(INVALID);
    }
    use Operation::*;
    let valid = match &request.op {
        Hello { events } => events.iter().copied().collect::<BTreeSet<_>>().len() == events.len(),
        Status { job_id, lease_id } => match (job_id, lease_id) {
            (Some(value), None) | (None, Some(value)) => id(value),
            (None, None) => true,
            _ => false,
        },
        Policy {
            policy_generation,
            revoked,
            ..
        } => {
            bytes.len() < MAX_POLICY
                && !bytes.iter().any(|b| b.is_ascii_whitespace() || *b == b'\\')
                && serial(*policy_generation)
                && revoked.len() <= 256
                && distinct_versions(revoked)
        }
        Launch {
            policy_generation, ..
        } => serial(*policy_generation),
        Exit { instance_id, .. } => id(instance_id),
        Activate {
            focus_id,
            target,
            app_id,
            instance_id,
            policy_generation,
        } => {
            id(focus_id)
                && match target {
                    Target::Browser => {
                        app_id.is_none() && instance_id.is_none() && policy_generation.is_none()
                    }
                    Target::App => {
                        app_id.is_some()
                            && instance_id.as_deref().is_some_and(id)
                            && policy_generation.is_some_and(serial)
                    }
                }
        }
        Quiesce { lease_id, .. } | Release { lease_id } => id(lease_id),
        Package {
            job_id,
            lease_id,
            kind,
            policy_generation,
            app_version,
            manifest_sha256,
            index_serial,
            index_payload_sha256,
            expires_at,
            ..
        } => {
            id(job_id)
                && id(lease_id)
                && match kind {
                    Kind::Install | Kind::Upgrade => {
                        policy_generation.is_some_and(serial)
                            && app_version
                                .as_deref()
                                .is_some_and(|value| version_parts(value).is_some())
                            && manifest_sha256.as_deref().is_some_and(digest)
                            && index_serial.is_some_and(serial)
                            && index_payload_sha256.as_deref().is_some_and(digest)
                            && expires_at
                                .as_deref()
                                .is_some_and(|value| expiration(value).is_some())
                    }
                    Kind::Uninstall => {
                        policy_generation.is_none()
                            && app_version.is_none()
                            && manifest_sha256.is_none()
                            && index_serial.is_none()
                            && index_payload_sha256.is_none()
                            && expires_at.is_none()
                    }
                }
        }
    };
    valid.then_some(request).ok_or(INVALID)
}

fn distinct_versions(items: &[Revocation]) -> bool {
    let Some(mut parts) = items
        .iter()
        .map(|item| version_parts(&item.app_version))
        .collect::<Option<Vec<_>>>()
    else {
        return false;
    };
    parts.sort_unstable_by(|a, b| a.compare(*b));
    parts
        .windows(2)
        .all(|pair| pair[0].compare(pair[1]) != Ordering::Equal)
}

pub(super) fn version_parts(input: &str) -> Option<Version<'_>> {
    if input.is_empty() || input.len() > 128 {
        return None;
    }
    let (epoch, rest) = if let Some((epoch, rest)) = input.split_once(':') {
        if !epoch.bytes().all(|byte| byte.is_ascii_digit()) {
            return None;
        }
        (epoch.parse::<i32>().ok()? as u32, rest)
    } else {
        (0, input)
    };
    let (upstream, revision) = match rest.rsplit_once('-') {
        Some((_, "")) => return None,
        Some(parts) => parts,
        None => (rest, "0"),
    };
    let common = |byte: u8| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'+' | b'~');
    let valid = upstream.as_bytes().first().is_some_and(u8::is_ascii_digit)
        && upstream
            .bytes()
            .all(|byte| common(byte) || matches!(byte, b'-' | b':'))
        && revision.bytes().all(common);
    valid.then_some(Version {
        epoch,
        upstream,
        revision,
    })
}

#[derive(Clone, Copy)]
pub(super) struct Version<'a> {
    epoch: u32,
    upstream: &'a str,
    revision: &'a str,
}

impl Version<'_> {
    pub(super) fn compare(self, other: Self) -> Ordering {
        self.epoch
            .cmp(&other.epoch)
            .then_with(|| compare_part(self.upstream, other.upstream))
            .then_with(|| compare_part(self.revision, other.revision))
    }
}

fn compare_part(a: &str, b: &str) -> Ordering {
    let rank = |value: Option<u8>| match value {
        Some(b'~') => -1,
        None | Some(b'0'..=b'9') => 0,
        Some(byte) if byte.is_ascii_alphabetic() => i16::from(byte),
        Some(byte) => i16::from(byte) + 256,
    };
    let (mut a, mut b) = (a.bytes().peekable(), b.bytes().peekable());
    while a.peek().is_some() || b.peek().is_some() {
        while a.peek().is_some_and(|byte| !byte.is_ascii_digit())
            || b.peek().is_some_and(|byte| !byte.is_ascii_digit())
        {
            let order = rank(a.peek().copied()).cmp(&rank(b.peek().copied()));
            if order != Ordering::Equal {
                return order;
            }
            a.next();
            b.next();
        }
        while a.next_if_eq(&b'0').is_some() {}
        while b.next_if_eq(&b'0').is_some() {}
        let mut order = Ordering::Equal;
        while let (Some(left), Some(right)) = (a.peek().copied(), b.peek().copied()) {
            if !left.is_ascii_digit() || !right.is_ascii_digit() {
                break;
            }
            order = order.then(left.cmp(&right));
            a.next();
            b.next();
        }
        order = a
            .peek()
            .is_some_and(u8::is_ascii_digit)
            .cmp(&b.peek().is_some_and(u8::is_ascii_digit))
            .then(order);
        if order != Ordering::Equal {
            return order;
        }
    }
    Ordering::Equal
}

pub(super) fn expiration(value: &str) -> Option<i64> {
    let bytes = value.as_bytes();
    if bytes.len() != 20 || [4, 7, 10, 13, 16, 19].map(|index| bytes[index]) != *b"--T::Z" {
        return None;
    }
    let number = |from, to| {
        let digits: &[u8] = bytes.get(from..to)?;
        digits.iter().all(u8::is_ascii_digit).then(|| {
            digits
                .iter()
                .fold(0_i32, |n, digit| n * 10 + i32::from(digit - b'0'))
        })
    };
    let (year, month, day) = (number(0, 4)?, number(5, 7)?, number(8, 10)?);
    let (hour, minute, second) = (number(11, 13)?, number(14, 16)?, number(17, 19)?);
    let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);
    let days = [
        31,
        28 + i32::from(leap),
        31,
        30,
        31,
        30,
        31,
        31,
        30,
        31,
        30,
        31,
    ];
    if year < 1
        || !(1..=12).contains(&month)
        || !(1..=days[month as usize - 1]).contains(&day)
        || hour > 23
        || minute > 59
        || second > 59
    {
        return None;
    }
    let mut time: libc::tm = unsafe { std::mem::zeroed() };
    time.tm_year = year - 1900;
    time.tm_mon = month - 1;
    time.tm_mday = day;
    time.tm_hour = hour;
    time.tm_min = minute;
    time.tm_sec = second;
    Some(unsafe { libc::timegm(&mut time) })
}
