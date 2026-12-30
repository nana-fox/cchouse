use std::{
    collections::BTreeMap,
    ffi::CString,
    fs::{self, File},
    io,
    os::{
        fd::{AsRawFd, OwnedFd, RawFd},
        unix::fs::{FileTypeExt, MetadataExt},
    },
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::Duration,
};

use tokio::{
    io::{AsyncRead, AsyncWrite, AsyncWriteExt, BufReader, copy_bidirectional},
    net::UnixStream,
    sync::{Notify, OwnedSemaphorePermit, Semaphore, watch},
    time::{sleep, timeout},
};
use tokio_vsock::VsockListener;

use super::{
    super::{Listener, listen, share::mount_id},
    Instance, Supervisor, fs as safe,
    group::{self, Group},
    wire::{Handshake, PROTOCOL_ERROR},
};
use crate::protocol::{PLUGIN_PORT, read_line};

const ENDPOINT_ROOT: &str = "/run/cch-plugins";
const HANDSHAKES: usize = 16;
const PER_PLUGIN: usize = 32;
const HELLO_MAX: usize = 1024;
const DIAL: Duration = Duration::from_secs(2);
const BIND_RETRY: Duration = Duration::from_secs(5);
const ACCEPT_RETRY: Duration = Duration::from_millis(100);
const ENDPOINT: &str = "endpoint_unverified";
const STALE: &str = "stale_instance";
// Linux asm-generic/socket.h, supported starting with 6.5. Always probe support.
const SO_PEERPIDFD: libc::c_int = 77;

pub(super) struct Endpoint {
    parent: File,
    dir: File,
    name: CString,
    device: u64,
    inode: u64,
    pub uid: u32,
    pub gid: u32,
    links: Mutex<Links>,
    cleanup: Mutex<()>,
    drained: Notify,
}

#[derive(Default)]
struct Links {
    revoked: bool,
    next: u64,
    sockets: BTreeMap<u64, Link>,
}

struct Link {
    web: bool,
    host: Option<RawFd>,
    upstream: RawFd,
    cancel: watch::Sender<bool>,
    established: bool,
}

impl Endpoint {
    pub fn create(id: &str, uid: u32, gid: u32) -> io::Result<Arc<Self>> {
        let run = safe::root_owned_path(Path::new("/run"))?;
        let parent = safe::ensure_dir(&run, c"cch-plugins", 0, 0, 0o711, false)?;
        Self::create_at(parent, id, uid, gid)
    }

    fn create_at(parent: File, id: &str, uid: u32, gid: u32) -> io::Result<Arc<Self>> {
        let name = CString::new(id)?;
        let dir = safe::ensure_dir(&parent, &name, uid, gid, 0o700, true)?;
        let stat = dir.metadata()?;
        Ok(Arc::new(Self {
            parent,
            dir,
            name,
            device: stat.dev(),
            inode: stat.ino(),
            uid,
            gid,
            links: Mutex::default(),
            cleanup: Mutex::default(),
            drained: Notify::new(),
        }))
    }

    pub fn socket_path(&self) -> PathBuf {
        Path::new(ENDPOINT_ROOT)
            .join(self.name.to_str().expect("hex instance id"))
            .join("http.sock")
    }

    fn identity_unchanged(&self) -> io::Result<()> {
        let actual = safe::open_node(&self.parent, &self.name)?;
        safe::directory(&actual, self.uid, self.gid, 0o700)?;
        let metadata = actual.metadata()?;
        let pinned = self.dir.metadata()?;
        if (metadata.dev(), metadata.ino()) != (self.device, self.inode)
            || (pinned.dev(), pinned.ino()) != (self.device, self.inode)
        {
            return Err(safe::invalid());
        }
        Ok(())
    }

    pub fn remove(&self, deadline: std::time::Instant) -> io::Result<()> {
        // A canceled spawn_blocking cleanup may still be unwinding when the
        // next generation tries to retire this instance.
        let _cleanup = self.cleanup.lock().unwrap();
        let dir = match safe::open_node(&self.parent, &self.name) {
            Ok(actual) => {
                let meta = actual.metadata()?;
                if (meta.dev(), meta.ino()) != (self.device, self.inode) {
                    return Err(safe::invalid());
                }
                actual
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(()),
            Err(error) => return Err(error),
        };
        safe::remove_open_tree(
            &self.parent,
            &self.name,
            dir,
            mount_id(&self.parent)?,
            deadline,
        )
    }

    fn open_socket(&self, web: bool) -> Result<File, &'static str> {
        let socket = safe::open_node(&self.dir, if web { c"web.sock" } else { c"http.sock" })
            .map_err(|error| {
                if error.kind() == io::ErrorKind::NotFound {
                    "unhealthy"
                } else {
                    ENDPOINT
                }
            })?;
        let stat = socket.metadata().map_err(|_| ENDPOINT)?;
        if !stat.file_type().is_socket()
            || stat.uid() != self.uid
            || (web && (stat.gid() != self.gid || stat.mode() & 0o7777 != 0o600))
            || mount_id(&socket).map_err(|_| ENDPOINT)?
                != mount_id(&self.dir).map_err(|_| ENDPOINT)?
        {
            return Err(ENDPOINT);
        }
        Ok(socket)
    }

    pub fn revoke(&self) {
        let mut links = self.links.lock().unwrap();
        links.revoked = true;
        Self::close_links(links.sockets.values());
    }

    pub fn close_forwarding(&self) {
        let links = self.links.lock().unwrap();
        Self::close_links(links.sockets.values().filter(|link| link.host.is_some()));
    }

    #[cfg(test)]
    pub fn forwarding_established(&self) -> bool {
        self.links
            .lock()
            .unwrap()
            .sockets
            .values()
            .any(|link| link.host.is_some() && link.established)
    }

    fn close_links<'a>(links: impl Iterator<Item = &'a Link>) {
        for link in links {
            for fd in link.host.into_iter().chain(std::iter::once(link.upstream)) {
                // The channel closes owned descriptors while holding this same lock.
                // A failed shutdown on an unconnected fd still wakes its cancellation.
                unsafe { libc::shutdown(fd, libc::SHUT_RDWR) };
            }
            link.cancel.send_replace(true);
        }
    }

    pub async fn await_drained(&self) {
        loop {
            let drained = self.drained.notified();
            if self.links.lock().unwrap().sockets.is_empty() {
                return;
            }
            drained.await;
        }
    }

    fn register<H: AsyncRead + AsRawFd>(
        self: &Arc<Self>,
        host: &mut Option<BufReader<H>>,
        slot: Option<OwnedSemaphorePermit>,
    ) -> Result<Channel<H>, &'static str> {
        self.register_link(host, slot, false)
    }

    fn register_link<H: AsyncRead + AsRawFd>(
        self: &Arc<Self>,
        host: &mut Option<BufReader<H>>,
        slot: Option<OwnedSemaphorePermit>,
        web: bool,
    ) -> Result<Channel<H>, &'static str> {
        let mut links = self.links.lock().unwrap();
        if links.revoked {
            return Err(STALE);
        }
        // Keep independent budgets for model traffic, the health probe and
        // the console (one control connection plus its HTTP connections).
        let limit = if web {
            PER_PLUGIN + 1
        } else if host.is_some() {
            PER_PLUGIN
        } else {
            1
        };
        if links
            .sockets
            .values()
            .filter(|link| link.web == web && link.host.is_some() == host.is_some())
            .count()
            >= limit
        {
            return Err("busy");
        }
        let fd = unsafe {
            libc::socket(
                libc::AF_UNIX,
                libc::SOCK_STREAM | libc::SOCK_CLOEXEC | libc::SOCK_NONBLOCK,
                0,
            )
        };
        let socket = safe::owned(fd)
            .and_then(|fd| UnixStream::from_std(std::os::unix::net::UnixStream::from(fd)))
            .map_err(|_| ENDPOINT)?;
        let (cancel, canceled) = watch::channel(false);
        let key = links.next;
        links.next = key.checked_add(1).ok_or("busy")?;
        links.sockets.insert(
            key,
            Link {
                web,
                host: host.as_ref().map(|stream| stream.get_ref().as_raw_fd()),
                upstream: socket.as_raw_fd(),
                cancel,
                established: false,
            },
        );
        Ok(Channel {
            web,
            endpoint: self.clone(),
            key,
            canceled,
            host: host.take(),
            socket: Some(socket),
            _slot: slot,
        })
    }
}

pub(super) struct Channel<H> {
    web: bool,
    endpoint: Arc<Endpoint>,
    key: u64,
    canceled: watch::Receiver<bool>,
    host: Option<BufReader<H>>,
    socket: Option<UnixStream>,
    _slot: Option<OwnedSemaphorePermit>,
}

impl<H> Drop for Channel<H> {
    fn drop(&mut self) {
        let mut links = self.endpoint.links.lock().unwrap();
        drop(self.host.take());
        drop(self.socket.take());
        links.sockets.remove(&self.key);
        if links.sockets.is_empty() {
            self.endpoint.drained.notify_one();
        }
    }
}

impl<H: AsyncRead + AsRawFd> Channel<H> {
    fn host_fd(&self) -> Option<RawFd> {
        self.host
            .as_ref()
            .map(|stream| stream.get_ref().as_raw_fd())
    }

    async fn connect(&mut self, instance: &Instance) -> Result<(), &'static str> {
        let host = self.host_fd();
        let stream = self.socket.as_ref().unwrap();
        let endpoint = self.endpoint.open_socket(self.web)?;
        let path = safe::path(&endpoint);
        let mut address: libc::sockaddr_un = unsafe { std::mem::zeroed() };
        address.sun_family = libc::AF_UNIX as libc::sa_family_t;
        let bytes = path.as_os_str().as_encoded_bytes();
        if bytes.len() >= address.sun_path.len() {
            return Err(ENDPOINT);
        }
        for (out, byte) in address.sun_path.iter_mut().zip(bytes) {
            *out = *byte as libc::c_char;
        }
        let connect = connect_unix(stream, &address);
        let mut canceled = self.canceled.clone();
        tokio::select! {
            biased;
            _ = canceled.wait_for(|canceled| *canceled) => return Err(STALE),
            _ = host_disconnected(host) => return Err(STALE),
            result = timeout(DIAL, connect) => result.map_err(|_| "unhealthy")?.map_err(|_| "unhealthy")?,
        }
        // This is the same lock used by registration and revocation. A current
        // endpoint can only be replaced after this endpoint has been revoked.
        let mut links = self.endpoint.links.lock().unwrap();
        if links.revoked || *self.canceled.borrow() || !instance.alive() {
            return Err(STALE);
        }
        let link = links.sockets.get_mut(&self.key).ok_or(STALE)?;
        let pidfd = verify_peer(stream, &self.endpoint, &instance.group).map_err(|_| ENDPOINT)?;
        self.endpoint.identity_unchanged().map_err(|_| ENDPOINT)?;
        if !group::alive(pidfd.as_raw_fd()) {
            return Err(ENDPOINT);
        }
        if self.web
            && group::pidfd_pid(pidfd.as_raw_fd()) != instance.child.get().map(|child| child.pid)
        {
            return Err(ENDPOINT);
        }
        link.established = true;
        Ok(())
    }
}

impl Channel<UnixStream> {
    pub(super) async fn open_web(instance: &Instance) -> Result<Self, &'static str> {
        let mut channel = instance.endpoint.register_link(&mut None, None, true)?;
        channel.connect(instance).await?;
        Ok(channel)
    }

    pub(super) fn stream(&mut self) -> &mut UnixStream {
        self.socket.as_mut().unwrap()
    }
}

async fn connect_unix(stream: &UnixStream, address: &libc::sockaddr_un) -> io::Result<()> {
    loop {
        let rc = unsafe {
            libc::connect(
                stream.as_raw_fd(),
                (address as *const libc::sockaddr_un).cast(),
                std::mem::size_of::<libc::sockaddr_un>() as libc::socklen_t,
            )
        };
        if rc == 0 {
            return Ok(());
        }
        let error = io::Error::last_os_error();
        match error.raw_os_error() {
            Some(libc::EINPROGRESS) => {
                stream.writable().await?;
                return stream.take_error()?.map_or(Ok(()), Err);
            }
            Some(libc::EAGAIN) => sleep(Duration::from_millis(10)).await,
            Some(libc::EINTR) => continue,
            _ => return Err(error),
        }
    }
}

fn socket_option<T>(stream: &impl AsRawFd, option: libc::c_int, value: &mut T) -> io::Result<()> {
    let size = std::mem::size_of::<T>() as libc::socklen_t;
    let mut actual = size;
    safe::checked(unsafe {
        libc::getsockopt(
            stream.as_raw_fd(),
            libc::SOL_SOCKET,
            option,
            (value as *mut T).cast(),
            &mut actual,
        )
    })?;
    if actual != size {
        return Err(safe::invalid());
    }
    Ok(())
}

fn peer_pidfd(stream: &impl AsRawFd) -> io::Result<OwnedFd> {
    let mut fd = -1;
    socket_option(stream, SO_PEERPIDFD, &mut fd)?;
    let fd = safe::owned(fd)?;
    let flags = unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_GETFD) };
    if flags < 0 || flags & libc::FD_CLOEXEC == 0 {
        return Err(safe::invalid());
    }
    Ok(fd)
}

fn verify_peer(stream: &UnixStream, endpoint: &Endpoint, leaf: &Group) -> io::Result<OwnedFd> {
    let mut peer: libc::ucred = unsafe { std::mem::zeroed() };
    socket_option(stream, libc::SO_PEERCRED, &mut peer)?;
    if peer.uid != endpoint.uid || peer.gid != endpoint.gid || peer.pid <= 0 {
        return Err(safe::invalid());
    }
    let pidfd = peer_pidfd(stream)?;
    let fd = pidfd.as_raw_fd();
    if !group::alive(fd)
        || group::pidfd_pid(fd) != Some(peer.pid)
        || !leaf.contains(peer.pid)
        || !group::ids(
            &fs::read_to_string(format!("/proc/{}/status", peer.pid))?,
            peer.uid,
            peer.gid,
        )
        || !group::alive(fd)
    {
        return Err(safe::invalid());
    }
    Ok(pidfd)
}

pub(super) fn probe_peer_pidfd() -> io::Result<()> {
    let (a, _b) = std::os::unix::net::UnixStream::pair()?;
    let fd = peer_pidfd(&a)?;
    if !group::alive(fd.as_raw_fd())
        || group::pidfd_pid(fd.as_raw_fd()) != Some(std::process::id() as i32)
    {
        return Err(safe::invalid());
    }
    Ok(())
}

pub(super) async fn healthy(instance: &Instance, path: &str) -> Result<bool, &'static str> {
    let mut channel = instance.endpoint.register::<UnixStream>(&mut None, None)?;
    let mut canceled = channel.canceled.clone();
    let probe = async {
        channel.connect(instance).await?;
        let socket = channel.socket.as_mut().unwrap();
        let request =
            format!("GET {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
        socket
            .write_all(request.as_bytes())
            .await
            .map_err(|_| "unhealthy")?;
        let mut reader = BufReader::new(socket);
        let mut line = Vec::new();
        let received = read_line(&mut reader, &mut line, 1024)
            .await
            .map_err(|_| "unhealthy")?;
        Ok(received && health_status(&line))
    };
    tokio::select! {
        biased;
        _ = canceled.wait_for(|value| *value) => Err(STALE),
        result = timeout(DIAL, probe) => result.unwrap_or(Ok(false)),
    }
}

fn health_status(line: &[u8]) -> bool {
    let Some(status) = line
        .strip_suffix(b"\r")
        .and_then(|line| line.strip_prefix(b"HTTP/1.1 "))
    else {
        return false;
    };
    matches!(status, [b'2', b'0'..=b'9', b'0'..=b'9', b' ', ..])
}

pub(super) async fn run(plugins: Arc<Supervisor>) {
    listen_loop::<VsockListener>(&plugins, || listen(PLUGIN_PORT), BIND_RETRY).await;
}

async fn listen_loop<L>(
    plugins: &Arc<Supervisor>,
    mut bind: impl FnMut() -> io::Result<L>,
    retry: Duration,
) where
    L: Listener,
    L::Stream: AsRawFd,
{
    let handshakes = Arc::new(Semaphore::new(HANDSHAKES));
    loop {
        match bind() {
            Ok(mut listener) => {
                plugins.forward_ready(true);
                loop {
                    let stream = match listener.next().await {
                        Ok(Some(stream)) => stream,
                        Ok(None) => continue,
                        Err(error) => {
                            eprintln!("cch-guestd: plugin listener accept failed");
                            if matches!(
                                error.raw_os_error(),
                                Some(libc::EBADF | libc::ENOTSOCK | libc::EINVAL)
                            ) {
                                break;
                            }
                            // Resource pressure on accept does not invalidate
                            // the listener or already registered connections.
                            sleep(ACCEPT_RETRY).await;
                            continue;
                        }
                    };
                    let Ok(permit) = handshakes.clone().try_acquire_owned() else {
                        continue;
                    };
                    let plugins = plugins.clone();
                    tokio::spawn(async move { serve(&plugins, stream, permit).await });
                }
            }
            Err(_) => eprintln!("cch-guestd: plugin listener bind failed"),
        }
        plugins.forward_ready(false);
        sleep(retry).await;
    }
}

pub(super) async fn serve<H: AsyncRead + AsyncWrite + Unpin + AsRawFd>(
    plugins: &Supervisor,
    stream: H,
    handshake_slot: OwnedSemaphorePermit,
) {
    let mut reader = BufReader::new(stream);
    let mut bytes = Vec::new();
    let hello = match timeout(DIAL, read_line(&mut reader, &mut bytes, HELLO_MAX - 1)).await {
        Ok(Ok(true)) => Handshake::parse(&bytes),
        _ => Err(PROTOCOL_ERROR),
    };
    let mut host = Some(reader);
    let admitted = hello.and_then(|hello| {
        plugins.admit(&hello, |instance, slot| {
            let channel = instance.endpoint.register(&mut host, Some(slot))?;
            Ok((instance.clone(), channel))
        })
    });
    let (instance, mut channel) = match admitted {
        Ok(value) => value,
        Err(code) => {
            reject(host.as_mut().unwrap(), code).await;
            return;
        }
    };
    let mut canceled = channel.canceled.clone();
    let host_fd = channel.host_fd();
    tokio::select! {
        biased;
        _ = canceled.wait_for(|value| *value) => {}
        _ = host_disconnected(host_fd) => {}
        _ = async {
            if let Err(code) = channel.connect(&instance).await {
                let code = if code == "unhealthy" { ENDPOINT } else { code };
                reject(channel.host.as_mut().unwrap(), code).await;
                return;
            }
            let host = channel.host.as_mut().unwrap();
            let socket = channel.socket.as_mut().unwrap();
            let ack = timeout(DIAL, host.write_all(b"{\"ok\":true}\n")).await;
            drop(handshake_slot);
            if matches!(ack, Ok(Ok(()))) {
                let _ = copy_bidirectional(host, socket).await;
            }
        } => {}
    }
}

async fn reject(stream: &mut (impl AsyncWrite + Unpin), code: &str) {
    let response = format!("{{\"ok\":false,\"code\":\"{code}\"}}\n");
    let _ = timeout(DIAL, stream.write_all(response.as_bytes())).await;
}

async fn host_disconnected(fd: Option<RawFd>) {
    let Some(fd) = fd else {
        return std::future::pending().await;
    };
    loop {
        let mut poll = libc::pollfd {
            fd,
            events: 0,
            revents: 0,
        };
        if unsafe { libc::poll(&mut poll, 1, 0) } > 0
            && poll.revents & (libc::POLLHUP | libc::POLLERR | libc::POLLNVAL) != 0
        {
            return;
        }
        // A write-half close alone is relayed by copy_bidirectional; it must
        // not discard a response still being sent by the plugin.
        sleep(Duration::from_millis(50)).await;
    }
}

#[cfg(test)]
pub(super) fn test_endpoint(root: &crate::linux::state::tests::Scratch) -> Arc<Endpoint> {
    let parent = File::open(&root.0).unwrap();
    Endpoint::create_at(parent, "hello-http", unsafe { libc::geteuid() }, unsafe {
        libc::getegid()
    })
    .unwrap()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::linux::state::tests::{BOOT, Scratch};
    use tokio::{io::AsyncReadExt, net::UnixListener};

    #[tokio::test]
    async fn handshake_time_and_size_bounds_close_the_connection() {
        let plugins = Supervisor::new(BOOT.into(), None);
        let slots = Arc::new(Semaphore::new(1));
        for (request, expected) in [
            (vec![b'x'; 1024], "protocol_error"),
            (b"{\"v\":1,\xff}\n".to_vec(), "protocol_error"),
            (format!("{{\"v\":1,\"guestd_boot_id\":\"{BOOT}\",\"sync_generation\":1,\"plugin_id\":\"hello-http\",\"instance_id\":\"{}\"}}\n", "1".repeat(32)).into_bytes(), "stale_generation"),
            (Vec::new(), "protocol_error"),
        ] {
            let (mut client, guest) = UnixStream::pair().unwrap();
            let permit = slots.clone().acquire_owned().await.unwrap();
            let client_exchange = async {
                client.write_all(&request).await.unwrap();
                let mut reply = Vec::new();
                client.read_to_end(&mut reply).await.unwrap();
                assert!(reply.len() <= 256);
                assert_eq!(serde_json::from_slice::<serde_json::Value>(&reply).unwrap()["code"], expected);
            };
            timeout(DIAL + Duration::from_secs(1), async {
                tokio::join!(serve(&plugins, guest, permit), client_exchange);
            }).await.unwrap();
            assert_eq!(slots.available_permits(), 1);
        }
    }

    #[tokio::test]
    async fn revoking_a_dial_closes_both_fds_before_the_table_drains() {
        let root = Scratch::new("hello-http-dial");
        let endpoint = test_endpoint(&root);
        let (mut client, host) = UnixStream::pair().unwrap();
        let mut host = Some(BufReader::new(host));
        let channel = endpoint.register(&mut host, None).unwrap();
        let mut canceled = channel.canceled.clone();
        let upstream = channel.socket.as_ref().unwrap().as_raw_fd();
        let test = async {
            canceled.wait_for(|value| *value).await.unwrap();
            drop(channel);
        };
        let stop = async {
            endpoint.revoke();
            endpoint.await_drained().await;
            assert!(endpoint.links.lock().unwrap().sockets.is_empty());
            assert_eq!(client.read(&mut [0]).await.unwrap(), 0);
            assert_eq!(unsafe { libc::fcntl(upstream, libc::F_GETFD) }, -1);
            assert!(matches!(
                endpoint.register::<UnixStream>(&mut None, None),
                Err(STALE)
            ));
        };
        timeout(Duration::from_secs(1), async {
            tokio::join!(test, stop);
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn web_links_survive_network_pause_but_not_instance_revocation() {
        use std::os::unix::fs::PermissionsExt;
        let root = Scratch::new("web-links");
        let endpoint = test_endpoint(&root);
        let path = root.0.join("hello-http/web.sock");
        let _listener = UnixListener::bind(&path).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o660)).unwrap();
        assert_eq!(endpoint.open_socket(true).unwrap_err(), ENDPOINT);
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
        endpoint.open_socket(true).unwrap();

        let web = || endpoint.register_link::<UnixStream>(&mut None, None, true);
        let links: Vec<_> = (0..=PER_PLUGIN).map(|_| web().unwrap()).collect();
        assert!(matches!(web(), Err("busy")));
        let health = endpoint.register::<UnixStream>(&mut None, None).unwrap();
        assert!(matches!(
            endpoint.register::<UnixStream>(&mut None, None),
            Err("busy")
        ));
        endpoint.close_forwarding();
        assert!(links.iter().all(|channel| !*channel.canceled.borrow()));
        endpoint.revoke();
        assert!(links.iter().all(|channel| *channel.canceled.borrow()));
        assert!(matches!(web(), Err(STALE)));
        drop((links, health));
        timeout(Duration::from_secs(1), endpoint.await_drained())
            .await
            .unwrap();
    }

    #[tokio::test]
    async fn verifies_peer_credentials_membership_and_pinned_directory_identity() {
        let root = Scratch::new("hello-http-peer");
        let mut endpoint = test_endpoint(&root);
        let (a, _b) = UnixStream::pair().unwrap();
        let current = Group::test_group(true);
        let foreign = Group::test_group(false);
        assert!(verify_peer(&a, &endpoint, &foreign).is_err());
        // A kernel without SO_PEERPIDFD must take the same fail-closed route as the probe.
        if probe_peer_pidfd().is_ok() {
            assert!(verify_peer(&a, &endpoint, &current).is_ok());
        } else {
            assert!(verify_peer(&a, &endpoint, &current).is_err());
        }
        let original_uid = endpoint.uid;
        Arc::get_mut(&mut endpoint).unwrap().uid = original_uid.wrapping_add(1);
        assert!(verify_peer(&a, &endpoint, &current).is_err());
        Arc::get_mut(&mut endpoint).unwrap().uid = original_uid;
        assert!(endpoint.identity_unchanged().is_ok());
        fs::rename(root.0.join("hello-http"), root.0.join("retired")).unwrap();
        fs::create_dir(root.0.join("hello-http")).unwrap();
        assert!(endpoint.identity_unchanged().is_err());
    }

    struct Faulty;

    impl Listener for Faulty {
        type Stream = UnixStream;
        async fn next(&mut self) -> io::Result<Option<Self::Stream>> {
            Err(io::Error::from_raw_os_error(libc::EBADF))
        }
    }

    struct Local(UnixListener);

    impl Listener for Local {
        type Stream = UnixStream;
        async fn next(&mut self) -> io::Result<Option<UnixStream>> {
            self.0.accept().await.map(|(stream, _)| Some(stream))
        }
    }

    #[tokio::test]
    async fn accept_resource_pressure_keeps_the_bound_listener_ready() {
        struct ResourcePressure(UnixListener, bool);

        impl Listener for ResourcePressure {
            type Stream = UnixStream;
            async fn next(&mut self) -> io::Result<Option<Self::Stream>> {
                if std::mem::take(&mut self.1) {
                    return Err(io::Error::from_raw_os_error(libc::EMFILE));
                }
                self.0.accept().await.map(|(stream, _)| Some(stream))
            }
        }

        let plugins = Arc::new(Supervisor::new(BOOT.into(), None));
        let mut events = plugins.subscribe();
        let root = Scratch::new("hello-http-accept");
        let path = root.0.join("plugin.sock");
        let mut listener = Some(ResourcePressure(UnixListener::bind(&path).unwrap(), true));
        let server = tokio::spawn(async move {
            listen_loop(
                &plugins,
                || listener.take().ok_or_else(safe::invalid),
                BIND_RETRY,
            )
            .await;
        });
        timeout(Duration::from_secs(2), async {
            assert_eq!(events.recv().await.unwrap()["ready"], true);
            let mut client = UnixStream::connect(&path).await.unwrap();
            client.write_all(b"{}\n").await.unwrap();
            let mut reply = Vec::new();
            client.read_to_end(&mut reply).await.unwrap();
            assert_eq!(reply, b"{\"ok\":false,\"code\":\"protocol_error\"}\n");
            assert!(matches!(
                events.try_recv(),
                Err(tokio::sync::broadcast::error::TryRecvError::Empty)
            ));
        })
        .await
        .unwrap();
        server.abort();
    }

    #[test]
    fn endpoint_cleanup_retries_deep_trees_without_following_symlinks() {
        let root = Scratch::new("hello-http-cleanup");
        let other = Scratch::new("hello-http-outside");
        let endpoint = test_endpoint(&root);
        let top = root.0.join("hello-http");
        let tail = top.join("nested/".repeat(160));
        fs::create_dir_all(&tail).unwrap();
        fs::write(tail.join("marker"), b"hello-http\n").unwrap();
        std::os::unix::fs::symlink(&other.0, top.join("http.sock")).unwrap();
        assert_eq!(endpoint.open_socket(false).unwrap_err(), ENDPOINT);
        assert_eq!(
            endpoint
                .remove(std::time::Instant::now())
                .unwrap_err()
                .kind(),
            io::ErrorKind::TimedOut
        );
        assert!(tail.exists());
        endpoint
            .remove(std::time::Instant::now() + Duration::from_secs(2))
            .unwrap();
        assert!(!top.exists());
        assert!(other.0.exists());
    }

    #[tokio::test]
    async fn handshake_saturation_drops_the_next_connection_without_waiting_or_replying() {
        let plugins = Arc::new(Supervisor::new(BOOT.into(), None));
        let mut events = plugins.subscribe();
        let root = Scratch::new("hello-http-handshakes");
        let path = root.0.join("plugin.sock");
        let mut listener = Some(Local(UnixListener::bind(&path).unwrap()));
        let forward = tokio::spawn(async move {
            listen_loop(
                &plugins,
                || listener.take().ok_or_else(safe::invalid),
                BIND_RETRY,
            )
            .await;
        });
        timeout(Duration::from_secs(1), async {
            assert_eq!(events.recv().await.unwrap()["ready"], true);
            let mut held = Vec::new();
            for _ in 0..HANDSHAKES {
                held.push(UnixStream::connect(&path).await.unwrap());
            }
            let mut excess = UnixStream::connect(&path).await.unwrap();
            assert_eq!(excess.read(&mut [0]).await.unwrap(), 0);
            drop(held);
        })
        .await
        .unwrap();
        forward.abort();
    }

    #[tokio::test]
    async fn bind_and_accept_failures_are_isolated_from_control_terminal_and_ssh() {
        let plugins = Arc::new(Supervisor::new(BOOT.into(), None));
        let mut events = plugins.subscribe();
        let forward = {
            let plugins = plugins.clone();
            tokio::spawn(async move {
                let mut attempt = 0;
                listen_loop(
                    &plugins,
                    || {
                        attempt += 1;
                        if attempt == 1 {
                            Err(io::Error::other("injected bind error"))
                        } else {
                            Ok(Faulty)
                        }
                    },
                    Duration::from_millis(10),
                )
                .await;
            })
        };
        let root = Scratch::new("hello-http-ports");
        let paths = [1024, 1025, 1026].map(|port| root.0.join(port.to_string()));
        let listeners = paths
            .each_ref()
            .map(|path| Local(UnixListener::bind(path).unwrap()));
        let echo = |mut stream: UnixStream| async move { stream.write_all(b"ok").await };
        let [control, terminal, ssh] = listeners;
        let rest = tokio::spawn(async move {
            tokio::try_join!(
                crate::linux::serve(control, 1, echo, None::<fn(UnixStream)>),
                crate::linux::serve(terminal, 1, echo, None::<fn(UnixStream)>),
                crate::linux::serve(ssh, 1, echo, None::<fn(UnixStream)>),
            )
        });
        timeout(Duration::from_secs(1), async {
            for ready in [false, true, false] {
                assert_eq!(events.recv().await.unwrap()["ready"], ready);
            }
            for path in &paths {
                let mut stream = UnixStream::connect(path).await.unwrap();
                let mut reply = [0; 2];
                stream.read_exact(&mut reply).await.unwrap();
                assert_eq!(&reply, b"ok");
            }
        })
        .await
        .unwrap();
        assert!(!rest.is_finished());
        rest.abort();
        forward.abort();
    }
}
