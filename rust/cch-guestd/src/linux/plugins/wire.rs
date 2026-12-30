use std::collections::BTreeSet;

use serde::Deserialize;
use serde_json::Value;

pub(super) const PROTOCOL_ERROR: &str = "protocol_error";
pub(super) const MAX_PLUGINS: usize = 32;
pub(super) const MAX_LEDGER: usize = 1024;
const MAX_STOP_IDS: usize = 256;

#[derive(Clone, Debug, Deserialize, Eq, PartialEq)]
#[serde(deny_unknown_fields)]
pub(super) struct Spec {
    pub id: String,
    pub version: String,
    pub sha256: String,
    pub tree_sha256: String,
    pub entry: String,
    pub enabled: bool,
    #[serde(default)]
    pub console: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Trial {
    pub id: String,
    pub guestd_boot_id: String,
    pub(super) item: Spec,
    op: TrialOp,
}

#[derive(Deserialize)]
enum TrialOp {
    #[serde(rename = "plugin_trial")]
    Trial,
}

impl Trial {
    pub(crate) fn parse(bytes: &[u8]) -> Result<Self, &'static str> {
        let shape: Value = serde_json::from_slice(bytes).map_err(|_| PROTOCOL_ERROR)?;
        if !shape["item"].is_object() {
            return Err(PROTOCOL_ERROR);
        }
        let request: Self = serde_json::from_slice(bytes).map_err(|_| PROTOCOL_ERROR)?;
        let TrialOp::Trial = request.op;
        let item = &request.item;
        if !hex(&request.guestd_boot_id, 32)
            || item.id != "magpie"
            || item.console
            || !item.enabled
            || !version(&item.version)
            || !hex(&item.sha256, 64)
            || !hex(&item.tree_sha256, 64)
            || !artifact_path(&item.entry)
        {
            return Err(PROTOCOL_ERROR);
        }
        Ok(request)
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Sync {
    pub id: String,
    pub guestd_boot_id: String,
    pub sync_generation: u64,
    pub(super) plugins: Vec<Spec>,
    #[serde(default)]
    pub(super) stop_ids: Vec<String>,
    op: SyncOp,
}

#[derive(Deserialize)]
enum SyncOp {
    #[serde(rename = "plugin_sync")]
    PluginSync,
}

impl Sync {
    pub(crate) fn parse(bytes: &[u8]) -> Result<Self, &'static str> {
        let shape: Value = serde_json::from_slice(bytes).map_err(|_| PROTOCOL_ERROR)?;
        if !shape.is_object()
            || !shape["plugins"].as_array().is_some_and(|plugins| {
                plugins.len() <= MAX_PLUGINS && plugins.iter().all(Value::is_object)
            })
        {
            return Err(PROTOCOL_ERROR);
        }
        let request: Self = serde_json::from_slice(bytes).map_err(|_| PROTOCOL_ERROR)?;
        let SyncOp::PluginSync = request.op;
        if !hex(&request.guestd_boot_id, 32) || request.stop_ids.len() > MAX_STOP_IDS {
            return Err(PROTOCOL_ERROR);
        }
        let mut ids = BTreeSet::new();
        let mut enabled = BTreeSet::new();
        for item in &request.plugins {
            if !plugin_id(&item.id)
                || (item.console && item.id != "magpie")
                || !version(&item.version)
                || !hex(&item.sha256, 64)
                || !hex(&item.tree_sha256, 64)
                || !artifact_path(&item.entry)
                || !ids.insert(&item.id)
            {
                return Err(PROTOCOL_ERROR);
            }
            if item.enabled {
                enabled.insert(&item.id);
            }
        }
        let mut stops = BTreeSet::new();
        for id in &request.stop_ids {
            if !plugin_id(id) || enabled.contains(id) || !stops.insert(id) {
                return Err(PROTOCOL_ERROR);
            }
        }
        Ok(request)
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Handshake {
    v: u32,
    pub guestd_boot_id: String,
    pub sync_generation: u64,
    pub plugin_id: String,
    pub instance_id: String,
}

impl Handshake {
    pub fn parse(bytes: &[u8]) -> Result<Self, &'static str> {
        if bytes.iter().find(|byte| !byte.is_ascii_whitespace()) != Some(&b'{') {
            return Err(PROTOCOL_ERROR);
        }
        let hello: Self = serde_json::from_slice(bytes).map_err(|_| PROTOCOL_ERROR)?;
        if hello.v != 1
            || !hex(&hello.guestd_boot_id, 32)
            || !hex(&hello.instance_id, 32)
            || hello.sync_generation == 0
            || !plugin_id(&hello.plugin_id)
        {
            return Err(PROTOCOL_ERROR);
        }
        Ok(hello)
    }
}

pub(super) fn hex(value: &str, len: usize) -> bool {
    value.len() == len
        && value
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

pub(super) fn plugin_id(value: &str) -> bool {
    let mut bytes = value.bytes();
    value.len() <= 32
        && bytes.next().is_some_and(alphanumeric)
        && bytes.all(|byte| alphanumeric(byte) || byte == b'-')
}

fn alphanumeric(byte: u8) -> bool {
    byte.is_ascii_lowercase() || byte.is_ascii_digit()
}

fn version(value: &str) -> bool {
    value.len() <= 32
        && value.split('.').count() == 3
        && value.split('.').all(|part| {
            !part.is_empty()
                && (part.len() == 1 || !part.starts_with('0'))
                && part.bytes().all(|byte| byte.is_ascii_digit())
        })
}

pub(super) fn artifact_component(component: &str) -> bool {
    !matches!(component, "" | "." | "..")
        && component.len() <= 255
        && !component.contains(['/', '\\'])
        && !component.chars().any(char::is_control)
}

fn artifact_path(path: &str) -> bool {
    path.len() <= 1024 && path.split('/').count() <= 8 && path.split('/').all(artifact_component)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Manifest {
    schema: u32,
    id: String,
    name: String,
    version: String,
    #[serde(default)]
    description: String,
    arch: String,
    entry: String,
    #[serde(default)]
    pub args: Vec<String>,
    pub health: Health,
    http: Http,
    capabilities: Vec<String>,
    #[serde(default)]
    pub resources: Resources,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Health {
    pub path: String,
    #[serde(default = "health_interval")]
    pub interval_ms: u64,
}

fn health_interval() -> u64 {
    5000
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Http {
    methods: Vec<String>,
    path_prefixes: Vec<String>,
    #[serde(default)]
    extra_request_headers: Vec<String>,
    response_types: Vec<String>,
}

#[derive(Deserialize)]
#[serde(default, deny_unknown_fields)]
pub(super) struct Resources {
    pub memory_max_mib: u64,
    pub cpu_max_pct: u32,
    pub pids_max: u32,
}

impl Default for Resources {
    fn default() -> Self {
        Self {
            memory_max_mib: 256,
            cpu_max_pct: 100,
            pids_max: 128,
        }
    }
}

impl Manifest {
    pub(super) fn parse(bytes: &[u8], spec: &Spec) -> Result<Self, &'static str> {
        const INVALID: &str = "manifest_invalid";
        if bytes.len() > 16 * 1024 {
            return Err(INVALID);
        }
        let shape: Value = serde_json::from_slice(bytes).map_err(|_| INVALID)?;
        if !shape.is_object()
            || !shape["health"].is_object()
            || !shape["http"].is_object()
            || shape
                .get("resources")
                .is_some_and(|value| !value.is_object())
        {
            return Err(INVALID);
        }
        let value: Self = serde_json::from_slice(bytes).map_err(|_| INVALID)?;
        let http = &value.http;
        if value.schema != 0
            || value.id != spec.id
            || value.version != spec.version
            || value.entry != spec.entry
            || value.arch != "linux-arm64"
            || value.name.is_empty()
            || !display_text(&value.name, 64)
            || !display_text(&value.description, 200)
            || value.args.len() > 32
            || value
                .args
                .iter()
                .any(|arg| arg.len() > 256 || arg.contains('\0'))
            || !http_path(&value.health.path)
            || !(1000..=60000).contains(&value.health.interval_ms)
            || !subset(
                &http.methods,
                &["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE"],
            )
            || !(1..=16).contains(&http.path_prefixes.len())
            || http
                .path_prefixes
                .iter()
                .any(|path| !http_path(path) || !path.ends_with('/'))
            || http.extra_request_headers.len() > 16
            || http
                .extra_request_headers
                .iter()
                .any(|header| !extra_header(header))
            || !subset(
                &http.response_types,
                &[
                    "application/json",
                    "application/x-ndjson",
                    "text/event-stream",
                    "text/plain",
                ],
            )
            || !subset(&value.capabilities, &["http", "sse"])
            || (http
                .response_types
                .iter()
                .any(|item| item == "text/event-stream")
                && !value.capabilities.iter().any(|item| item == "sse"))
            || !(32..=1024).contains(&value.resources.memory_max_mib)
            || !(10..=200).contains(&value.resources.cpu_max_pct)
            || !(16..=512).contains(&value.resources.pids_max)
        {
            return Err(INVALID);
        }
        Ok(value)
    }
}

fn display_text(value: &str, max: usize) -> bool {
    value.chars().count() <= max
        && !value.chars().any(|c| {
            c.is_control()
                || matches!(c, '\u{061c}' | '\u{200e}'..='\u{200f}'
                | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
        })
}

fn subset(values: &[String], allowed: &[&str]) -> bool {
    let mut seen = BTreeSet::new();
    !values.is_empty()
        && values
            .iter()
            .all(|value| allowed.contains(&value.as_str()) && seen.insert(value))
}

fn http_path(path: &str) -> bool {
    if path.len() > 128
        || !path.starts_with('/')
        || path.contains("//")
        || path.split('/').any(|part| matches!(part, "." | ".."))
    {
        return false;
    }
    let mut bytes = path.bytes();
    while let Some(byte) = bytes.next() {
        if byte == b'%' {
            let Some((high, low)) = bytes.next().zip(bytes.next()) else {
                return false;
            };
            if !high.is_ascii_hexdigit()
                || !low.is_ascii_hexdigit()
                || matches!(
                    [high.to_ascii_lowercase(), low.to_ascii_lowercase()],
                    [b'2', b'e' | b'f'] | [b'5', b'c'] | [b'0', b'0']
                )
            {
                return false;
            }
        } else if !byte.is_ascii_alphanumeric() && !b"-._~!$&'()*+,;=:@/".contains(&byte) {
            return false;
        }
    }
    true
}

fn extra_header(header: &str) -> bool {
    const RESERVED: &[&str] = &[
        "host",
        "authorization",
        "proxy-authorization",
        "proxy-authenticate",
        "proxy-connection",
        "cookie",
        "cookie2",
        "set-cookie",
        "x-api-key",
        "origin",
        "referer",
        "forwarded",
        "via",
        "x-real-ip",
        "connection",
        "keep-alive",
        "te",
        "trailer",
        "transfer-encoding",
        "upgrade",
        "http2-settings",
        "expect",
        "content-length",
        "content-encoding",
        "accept-encoding",
        "www-authenticate",
        "alt-used",
    ];
    !header.is_empty()
        && header
            .bytes()
            .all(|byte| alphanumeric(byte) || b"!#$%&'*+-.^`_|~".contains(&byte))
        && !RESERVED.contains(&header)
        && !["sec-", "proxy-", "x-forwarded-", "cch-"]
            .iter()
            .any(|prefix| header.starts_with(prefix))
}

#[cfg(test)]
pub(super) mod tests {
    use super::*;
    use crate::linux::state::tests::BOOT;
    use serde_json::json;

    pub fn spec() -> Value {
        json!({
            "id": "hello-http", "version": "0.1.0", "sha256": "1".repeat(64),
            "tree_sha256": "2".repeat(64), "entry": "bin/hello-http", "enabled": true,
        })
    }

    pub fn sync(generation: u64, plugins: Vec<Value>, stops: Vec<&str>) -> Value {
        json!({
            "id": "1", "op": "plugin_sync", "guestd_boot_id": BOOT,
            "sync_generation": generation, "plugins": plugins, "stop_ids": stops,
        })
    }

    #[test]
    fn trial_binds_a_single_magpie_tree_without_management_or_stop_commands() {
        let mut body = json!({"id":"1", "op":"plugin_trial", "guestd_boot_id":BOOT, "item":spec()});
        assert!(Trial::parse(body.to_string().as_bytes()).is_err());
        body["item"]["id"] = json!("magpie");
        assert!(Trial::parse(body.to_string().as_bytes()).is_ok());
        for (key, value) in [
            ("console", json!(true)),
            ("enabled", json!(false)),
            ("entry", json!("../bin")),
            ("sha256", json!("bad")),
            ("tree_sha256", json!("bad")),
            ("home", json!("/")),
        ] {
            let mut invalid = body.clone();
            invalid["item"][key] = value;
            assert!(Trial::parse(invalid.to_string().as_bytes()).is_err());
        }
        body["stop_ids"] = json!(["magpie"]);
        assert!(Trial::parse(body.to_string().as_bytes()).is_err());
    }

    #[test]
    fn sync_rejects_duplicate_and_unknown_fields_and_out_of_bounds_inputs() {
        let valid = sync(1, vec![spec()], vec![]);
        let input = valid.to_string();
        assert!(Sync::parse(input.as_bytes()).is_ok());
        for invalid in [
            input.replacen("\"op\":", "\"op\":\"plugin_sync\",\"op\":", 1),
            input.replacen("\"version\":", "\"version\":\"0.1.0\",\"version\":", 1),
            input.replacen("\"version\":", "\"uid\":42,\"version\":", 1),
            input.replacen("\"plugins\":", "\"port\":12345,\"plugins\":", 1),
            input.replace("bin/hello-http", "../hello-http"),
            input.replace("bin/hello-http", "/hello-http"),
            input.replace("0.1.0", "00.1.0"),
            input.replace("true", "null"),
            input.replace("\"stop_ids\":[]", "\"stop_ids\":null"),
            sync(1, vec![spec(), spec()], vec![]).to_string(),
            sync(1, vec![spec()], vec!["hello-http"]).to_string(),
            sync(1, vec![], vec!["hello-http", "hello-http"]).to_string(),
            sync(1, vec![spec(); 33], vec![]).to_string(),
            sync(1, vec![], vec!["hello-http"; 257]).to_string(),
            sync(
                1,
                vec![json!([
                    "hello-http",
                    "0.1.0",
                    "1".repeat(64),
                    "2".repeat(64),
                    "bin/hello-http",
                    true
                ])],
                vec![],
            )
            .to_string(),
        ] {
            assert!(Sync::parse(invalid.as_bytes()).is_err());
        }
    }

    #[test]
    fn manifest_is_closed_at_every_level_and_rejects_invalid_paths() {
        let spec = serde_json::from_value(spec()).unwrap();
        let valid = json!({
            "schema": 0, "id": "hello-http", "name": "Hello HTTP", "arch": "linux-arm64",
            "version": "0.1.0", "entry": "bin/hello-http", "health": {"path": "/healthz"},
            "http": {"methods":["GET"],"path_prefixes":["/v1/"],"response_types":["text/plain"]},
            "capabilities": ["http"],
        });
        assert!(Manifest::parse(valid.to_string().as_bytes(), &spec).is_ok());
        let input = valid.to_string();
        for invalid in [
            input.replacen("\"schema\":", "\"env\":[],\"schema\":", 1),
            input.replacen("\"schema\":", "\"port\":12345,\"schema\":", 1),
            input.replacen("\"schema\":", "\"args\":null,\"schema\":", 1),
            input.replacen(
                "\"schema\":",
                "\"resources\":{\"pids_max\":15},\"schema\":",
                1,
            ),
            input.replacen("\"path\":", "\"path\":\"/healthz\",\"path\":", 1),
            input.replacen(
                "\"methods\":",
                "\"extra_request_headers\":[\"authorization\"],\"methods\":",
                1,
            ),
            input.replace("/healthz", "/%2E/foo"),
            input.replace("/healthz", "/healthz?query"),
            input.replace("/healthz", "//healthz"),
            input.replace("/v1/", "/v1"),
            input.replace("text/plain", "text/event-stream"),
            input.replace("{\"path\":\"/healthz\"}", "[\"/healthz\", 5000]"),
        ] {
            assert!(Manifest::parse(invalid.as_bytes(), &spec).is_err());
        }
    }

    #[test]
    fn handshake_requires_a_strict_object_with_live_ticket_fields() {
        let hello = json!({
            "v":1, "guestd_boot_id":BOOT, "sync_generation":1,
            "plugin_id":"hello-http", "instance_id":"1".repeat(32),
        });
        let input = hello.to_string();
        assert!(Handshake::parse(input.as_bytes()).is_ok());
        for invalid in [
            input.replace("\"v\":1", "\"v\":true"),
            input.replace("\"v\":1", "\"v\":1,\"v\":1"),
            input.replace("\"v\":1", "\"v\":2"),
            input.replace("\"v\":1", "\"v\":1,\"port\":49153"),
            input.replace("\"sync_generation\":1", "\"sync_generation\":0"),
            input.replace(BOOT, "short"),
            input.replace("hello-http", "../hello-http"),
            json!([1, BOOT, 1, "hello-http", "1".repeat(32)]).to_string(),
        ] {
            assert!(Handshake::parse(invalid.as_bytes()).is_err());
        }
    }
}
