use std::{
    net::Ipv4Addr,
    sync::{Arc, Mutex, Weak},
    time::Duration,
};

use serde::Deserialize;
use serde_json::{Value, json};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt, copy_bidirectional},
    net::{TcpListener, TcpStream, UnixStream},
    task::JoinSet,
    time::timeout,
};

use super::{
    super::desktop::{Desktop, open_via_singleton},
    Instance, Status, Supervisor, boot_id,
    forward::Channel,
};

const STALE: &str = "stale_instance";
const UNAVAILABLE: &str = "web_unavailable";

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Request {
    id: String,
    op: String,
    plugin_id: String,
    instance_id: String,
}

impl Request {
    pub(crate) fn parse(bytes: &[u8]) -> Option<Self> {
        if bytes.len() > 1024 || bytes.iter().find(|b| !b.is_ascii_whitespace()) != Some(&b'{') {
            return None;
        }
        let request: Self = serde_json::from_slice(bytes).ok()?;
        let number = request.id.parse::<u64>().ok()?;
        (number > 0
            && number.to_string() == request.id
            && request.op == "plugin_web_open"
            && request.plugin_id == "magpie"
            && request.instance_id.len() == 32
            && request
                .instance_id
                .bytes()
                .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase()))
        .then_some(request)
    }
}

pub(super) struct Console {
    opening: tokio::sync::Mutex<()>,
    // None permanently closes admission, including an open waiting for an ACK.
    active: Mutex<Option<JoinSet<()>>>,
}

impl Console {
    pub(super) fn for_manifest(id: &str, args: &[String]) -> Option<Self> {
        (id == "magpie" && args == ["cch-plugin", "--cch-manage-v1", "--cch-web-v1"]).then(|| {
            Self {
                opening: Default::default(),
                active: Mutex::new(Some(JoinSet::new())),
            }
        })
    }

    pub(super) fn revoke(&self) {
        self.active.lock().unwrap().take();
    }

    async fn replace(&self) -> Result<(), &'static str> {
        let mut old = {
            let mut active = self.active.lock().unwrap();
            std::mem::take(active.as_mut().ok_or(STALE)?)
        };
        old.shutdown().await;
        Ok(())
    }
}

impl Supervisor {
    pub(crate) async fn open_web(&self, request: Request, desktop: Arc<Desktop>) -> Value {
        match self.open_console(&request, desktop).await {
            Ok(()) => json!({"id":request.id,"ok":true}),
            Err(code) => json!({"id":request.id,"ok":false,"code":code}),
        }
    }

    async fn open_console(
        &self,
        request: &Request,
        desktop: Arc<Desktop>,
    ) -> Result<(), &'static str> {
        let instance = {
            let inner = self.inner.lock().unwrap();
            let slot = inner.ledger.get(&request.plugin_id).ok_or(STALE)?;
            let instance = slot.instance.as_ref().ok_or(STALE)?;
            if inner.forward_ready != Some(true)
                || slot.status != Status::Running
                || slot.desired.is_none()
                || instance.id != request.instance_id
                || !instance.alive()
            {
                return Err(STALE);
            }
            instance.clone()
        };
        let console = instance.web.as_ref().ok_or("unsupported")?;
        let _admit = console.opening.try_lock().map_err(|_| "busy")?;
        if desktop.chromium_pause.is_paused() {
            return Err("browser_paused");
        }
        console.replace().await?;
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0))
            .await
            .map_err(|_| UNAVAILABLE)?;
        let port = listener.local_addr().map_err(|_| UNAVAILABLE)?.port();
        let random = || boot_id().map_err(|_| UNAVAILABLE);
        let id = random()?;
        let ticket = random()? + &random()?;
        let control = timeout(Duration::from_secs(4), async {
            let mut channel = Channel::open_web(&instance).await?;
            let mut frame = format!("C{id}").into_bytes();
            frame.extend_from_slice(&port.to_be_bytes());
            frame.extend_from_slice(ticket.as_bytes());
            let stream = channel.stream();
            stream.write_all(&frame).await.map_err(|_| UNAVAILABLE)?;
            if stream.read_u8().await.ok() != Some(b'R') {
                return Err(UNAVAILABLE);
            }
            Ok(channel)
        })
        .await
        .map_err(|_| UNAVAILABLE)?
        .map_err(|_| UNAVAILABLE)?;
        if desktop.chromium_pause.is_paused() {
            return Err("browser_paused");
        }
        if !instance.alive() || console.active.lock().unwrap().is_none() {
            return Err(STALE);
        }
        let user = desktop.user.clone();
        let target = format!("http://{id}.localhost:{port}/?ticket={ticket}");
        tokio::task::spawn_blocking(move || open_via_singleton(&user, &target))
            .await
            .ok()
            .and_then(Result::ok)
            .ok_or("browser_unavailable")?;
        // The singleton ACK commits the opening to this instance, independently
        // of future control reconnects. Before it, cancellation drops both fds.
        let mut active = console.active.lock().unwrap();
        active.as_mut().ok_or(STALE)?.spawn(serve(
            listener,
            control,
            id,
            Arc::downgrade(&instance),
        ));
        Ok(())
    }
}

async fn serve(
    listener: TcpListener,
    mut control: Channel<UnixStream>,
    id: String,
    instance: Weak<Instance>,
) {
    let mut relays = JoinSet::new();
    loop {
        tokio::select! {
            biased;
            _ = control.stream().read_u8() => break,
            _ = relays.join_next(), if !relays.is_empty() => {},
            client = listener.accept() => {
                let Ok((client, _)) = client else { break };
                if relays.len() < 32 {
                    relays.spawn(relay(client, format!("D{id}"), instance.clone()));
                }
            }
        }
    }
}

async fn relay(mut client: TcpStream, prefix: String, instance: Weak<Instance>) {
    let Some(instance) = instance.upgrade() else {
        return;
    };
    let Ok(mut channel) = Channel::open_web(&instance).await else {
        return;
    };
    drop(instance);
    // Never forward a browser-supplied byte until data mode is irrevocably selected.
    if channel.stream().write_all(prefix.as_bytes()).await.is_ok() {
        let _ = copy_bidirectional(&mut client, channel.stream()).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn web_only_for_opted_in_magpie_and_each_open_retires_the_previous_listener() {
        let args = [
            "cch-plugin".into(),
            "--cch-manage-v1".into(),
            "--cch-web-v1".into(),
        ];
        assert!(Console::for_manifest("hello-http", &args).is_none());
        assert!(Console::for_manifest("magpie", &args[..2]).is_none());
        let console = Console::for_manifest("magpie", &args).unwrap();
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let address = listener.local_addr().unwrap();
        console
            .active
            .lock()
            .unwrap()
            .as_mut()
            .unwrap()
            .spawn(async move {
                let _ = listener.accept().await;
            });
        console.replace().await.unwrap();
        assert!(TcpStream::connect(address).await.is_err());
        console.revoke();
        assert_eq!(console.replace().await, Err(STALE));
    }
}
