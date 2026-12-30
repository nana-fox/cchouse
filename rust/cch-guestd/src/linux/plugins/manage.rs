//! Private, read-only provider discovery. Never relay plugin bytes or error text.
use std::{
    collections::BTreeSet,
    os::{fd::OwnedFd, unix::net::UnixStream as Socket},
    sync::Arc,
    time::Duration,
};

use serde::Deserialize;
use serde_json::{Value, json};
use tokio::{
    io::{AsyncWriteExt, BufReader},
    net::UnixStream,
    sync::{Mutex, watch},
    time::{Instant, timeout_at},
};

use super::{Instance, Status, Supervisor, wire};
use crate::protocol::{line, read_line};

#[cfg(test)]
mod tests;

const FAILED: &str = "unavailable";
const LIMIT: usize = 65535;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Empty {}

#[derive(Clone, Copy, Deserialize)]
#[serde(rename_all = "lowercase")]
enum Action {
    Inspect,
    Recheck,
    Console,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Request {
    id: String,
    op: String,
    plugin_id: String,
    instance_id: String,
    action: Action,
    body: Empty,
}

impl Request {
    pub(crate) fn parse(bytes: &[u8], shape: &Value) -> Option<Self> {
        if bytes.len() >= 16384 || !shape["body"].is_object() || !shape["action"].is_string() {
            return None;
        }
        let request: Self = serde_json::from_slice(bytes).ok()?;
        let Empty {} = request.body;
        (request.op == "plugin_manage"
            && request
                .id
                .parse::<u64>()
                .is_ok_and(|id| id > 0 && id.to_string() == request.id)
            && wire::plugin_id(&request.plugin_id)
            && wire::hex(&request.instance_id, 32))
        .then_some(request)
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Success {
    seq: u64,
    ok: bool,
    body: Directory,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Failure {
    seq: u64,
    ok: bool,
    code: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Directory {
    revision: String,
    models: String,
    complete: bool,
    total: u32,
    providers: Vec<Provider>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Provider {
    id: String,
    name: String,
    source: String,
    kind: String,
    model_count: Option<u32>,
    enabled: bool,
}

fn allowed_name(name: &str) -> bool {
    let base = match name.rsplit_once(' ') {
        Some((base, n))
            if n.parse::<u8>()
                .is_ok_and(|i| (1..=32).contains(&i) && i.to_string() == n) =>
        {
            base
        }
        _ => name,
    };
    matches!(
        base,
        "Claude Code"
            | "ChatGPT"
            | "Codex"
            | "Copilot"
            | "GitHub Copilot"
            | "Gemini"
            | "Gemini CLI"
            | "Anthropic"
            | "OpenAI"
            | "Google"
            | "OpenRouter"
            | "DeepSeek"
            | "自定义服务"
            | "其他扩展来源"
    )
}

type Response = Result<Value, &'static str>;

fn decode(bytes: &[u8]) -> Option<(u64, Response)> {
    // serde structs also accept positional arrays. Check the shape and required
    // nullable field, then decode the original bytes to reject duplicate keys.
    let shape: Value = serde_json::from_slice(bytes).ok()?;
    if !shape.is_object() {
        return None;
    }
    if shape["ok"] == false {
        let failure: Failure = serde_json::from_slice(bytes).ok()?;
        let code = match failure.code.as_str() {
            "storage" => "storage",
            "unavailable" => FAILED,
            _ => return None,
        };
        return (!failure.ok).then_some((failure.seq, Err(code)));
    }
    let rows = shape["body"]["providers"].as_array()?;
    if rows.len() > 32 || !rows.iter().all(|row| row.get("model_count").is_some()) {
        return None;
    }
    let Success { seq, ok, body } = serde_json::from_slice(bytes).ok()?;
    if !ok
        || !wire::hex(&body.revision, 32)
        || !matches!(body.models.as_str(), "unknown" | "empty" | "available")
        || body.total > i32::MAX as u32
        || body.total.min(32) as usize != rows.len()
    {
        return None;
    }
    let mut ids = BTreeSet::new();
    let mut providers = Vec::new();
    for row in body.providers {
        if !wire::hex(&row.id, 32)
            || !ids.insert(row.id.clone())
            || !allowed_name(&row.name)
            || !matches!(row.source.as_str(), "configured" | "discovered")
            || !matches!(row.kind.as_str(), "subscription" | "api" | "other")
            || row.model_count.is_some_and(|n| n > i32::MAX as u32)
        {
            return None;
        }
        providers.push(json!({"id":row.id,"name":row.name,"source":row.source,
            "kind":row.kind,"model_count":row.model_count,"enabled":row.enabled}));
    }
    Some((
        seq,
        Ok(json!({"revision":body.revision,"models":body.models,
        "complete":body.complete,"total":body.total,"providers":providers})),
    ))
}

struct Session {
    stream: BufReader<UnixStream>,
    sent: u64,
    received: u64,
    reading: Vec<u8>,
}

pub(super) struct Channel {
    io: Mutex<Option<Session>>,
    epoch: watch::Sender<bool>,
}

impl Channel {
    fn new(stream: UnixStream) -> Self {
        Self {
            io: Mutex::new(Some(Session {
                stream: BufReader::new(stream),
                sent: 0,
                received: 0,
                reading: Vec::new(),
            })),
            epoch: watch::channel(true).0,
        }
    }

    pub(super) fn open(args: &[String]) -> (Option<Self>, Option<OwnedFd>) {
        if !args.iter().any(|arg| arg == "--cch-manage-v1") {
            return (None, None);
        }
        let pair = Socket::pair().and_then(|(host, plugin)| {
            host.set_nonblocking(true)?;
            Ok((UnixStream::from_std(host)?, plugin))
        });
        match pair {
            Ok((host, plugin)) => (Some(Self::new(host)), Some(plugin.into())),
            Err(_) => (
                Some(Self {
                    io: Mutex::new(None),
                    epoch: watch::channel(false).0,
                }),
                None,
            ),
        }
    }

    pub(super) fn invalidate(&self, stop: bool) {
        self.epoch.send_modify(|active| *active &= !stop);
        if stop && let Ok(mut io) = self.io.try_lock() {
            io.take();
        }
    }

    async fn query(
        &self,
        action: Action,
        budget: Duration,
        current: impl Fn() -> bool,
    ) -> Response {
        let deadline = Instant::now() + budget;
        let mut epoch = self.epoch.subscribe();
        let mut slot = self.io.try_lock().map_err(|_| FAILED)?;
        if !*epoch.borrow() || epoch.has_changed().unwrap_or(true) || !current() {
            return Err(FAILED);
        }
        // Taking the stream makes partial writes, cancellation, EOF, bad frames
        // and truncated replies terminal for management only.
        let mut io = slot.take().ok_or(FAILED)?;
        if !io.reading.is_empty() {
            return Err(FAILED);
        }
        io.sent = io.sent.checked_add(1).ok_or(FAILED)?;
        let action = match action {
            Action::Inspect => "inspect",
            Action::Recheck => "recheck",
            Action::Console => "console",
        };
        let bytes =
            line(&json!({"seq":io.sent,"action":action,"body":{}}), 16383).map_err(|_| FAILED)?;
        let mut remaining = bytes.as_slice();
        while !remaining.is_empty() {
            tokio::select! {
                biased;
                _ = epoch.changed() => {
                    if *epoch.borrow() && remaining.len() == bytes.len() {
                        io.sent -= 1;
                        *slot = Some(io);
                    }
                    return Err(FAILED);
                }
                write = timeout_at(deadline, io.stream.get_mut().write(remaining)) => {
                    let n = write.map_err(|_| FAILED)?.map_err(|_| FAILED)?;
                    if n == 0 { return Err(FAILED); }
                    remaining = &remaining[n..];
                }
            }
        }
        // Disconnect may cancel the reader. A clean boundary permits the next
        // connection to drain the late reply, while a partial frame cannot resume.
        *slot = Some(io);
        loop {
            let io = slot.as_mut().ok_or(FAILED)?;
            let read = tokio::select! {
                biased;
                _ = epoch.changed() => {
                    // Temporary withdrawal invalidates the pending result too.
                    // Resume only at a frame boundary and drain by sequence.
                    if !*epoch.borrow() || !io.reading.is_empty() {
                        slot.take();
                    }
                    return Err(FAILED);
                },
                read = timeout_at(deadline,read_line(&mut io.stream,&mut io.reading,LIMIT)) => read,
            };
            let mut io = slot.take().ok_or(FAILED)?;
            match read {
                Err(_) if io.reading.is_empty() => {
                    *slot = Some(io);
                    return Err(FAILED);
                }
                Ok(Ok(true)) => {}
                _ => return Err(FAILED),
            }
            let (seq, response) = decode(&io.reading)
                .or_else(|| {
                    #[derive(Deserialize)]
                    #[serde(deny_unknown_fields)]
                    struct Link {
                        seq: u64,
                        ok: bool,
                        body: String,
                    }
                    let link: Link = serde_json::from_slice(&io.reading).ok()?;
                    link.ok.then(|| (link.seq, Ok(Value::String(link.body))))
                })
                .ok_or(FAILED)?;
            io.reading.clear();
            if seq <= io.received || seq > io.sent {
                return Err(FAILED);
            }
            io.received = seq;
            let done = seq == io.sent;
            *slot = Some(io);
            if done {
                return response;
            }
        }
    }
}

impl Supervisor {
    fn target(&self, request: &Request) -> Option<Arc<Instance>> {
        let inner = self.inner.lock().unwrap();
        let slot = inner.ledger.get(&request.plugin_id)?;
        let instance = slot.instance.as_ref()?;
        (inner.forward_ready == Some(true)
            && slot.status == Status::Running
            && slot.desired.is_some()
            && instance.id == request.instance_id
            && instance.alive())
        .then(|| instance.clone())
    }

    pub(crate) async fn manage(self: Arc<Self>, request: Request) -> Value {
        if matches!(request.action, Action::Console) {
            return Self::error(&request.id, FAILED);
        }
        let response = self.read_directory(&request).await;
        match response {
            Ok(body) if body.is_object() => json!({"id":request.id,"ok":true,"body":body}),
            Ok(_) => Self::error(&request.id, FAILED),
            Err(code) => Self::error(&request.id, code),
        }
    }

    pub(crate) async fn manage_in_guest(
        self: Arc<Self>,
        request: Request,
        desktop: Arc<crate::linux::desktop::Desktop>,
    ) -> Value {
        if !matches!(request.action, Action::Console) {
            return self.manage(request).await;
        }
        let open = async {
            if request.plugin_id != "magpie" {
                return None;
            }
            let Value::String(link) = self.read_directory(&request).await.ok()? else {
                return None;
            };
            let instance = self.target(&request)?;
            let uid = instance.endpoint.uid;
            let pid = instance.child.get()?.pid;
            let port =
                tokio::task::spawn_blocking(move || super::isolation::tcp_listener(uid, Some(pid)))
                    .await
                    .ok()?
                    .ok()??;
            let key = link.strip_prefix(&format!("http://127.0.0.1:{port}/?k="))?;
            if !wire::hex(key, 32) || self.target(&request).is_none() {
                return None;
            }
            desktop.open_in_browser(&link, false).await.ok()
        };
        match open.await {
            Some(()) => json!({"id":request.id,"ok":true}),
            None => Self::error(&request.id, FAILED),
        }
    }

    async fn read_directory(&self, request: &Request) -> Response {
        let instance = self.target(request).ok_or(FAILED)?;
        let channel = instance.management.as_ref().ok_or("unsupported")?;
        let epoch = channel.epoch.subscribe();
        let current = || {
            self.target(request)
                .is_some_and(|active| Arc::ptr_eq(&active, &instance))
                && !epoch.has_changed().unwrap_or(true)
                && *epoch.borrow()
        };
        let budget = match request.action {
            Action::Inspect | Action::Console => 5,
            Action::Recheck => 10,
        };
        let result = channel
            .query(request.action, Duration::from_secs(budget), current)
            .await;
        if !current() {
            return Err(FAILED);
        }
        result
    }
}
