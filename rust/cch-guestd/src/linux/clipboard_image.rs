use std::{io, process::Stdio, sync::Arc, time::Duration};

use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    sync::Mutex,
    task::JoinHandle,
    time::{Instant, sleep_until, timeout_at},
};

use super::user::{GuestUser, Spawn};
use crate::protocol::{
    ClipboardImageBegin, ClipboardImageChunk, MAX_CLIPBOARD_IMAGE_CHUNK, invalid,
};

const PNG_MAGIC: &[u8] = b"\x89PNG\r\n\x1a\n";

#[derive(Default)]
pub(super) struct Images {
    pending: Option<Pending>,
    timer: Option<JoinHandle<()>>,
}

struct Pending {
    id: String,
    bytes: Vec<u8>,
    total: usize,
    sha256: String,
    ttl: Duration,
    deadline: Instant,
}

impl Images {
    pub(super) fn begin(&mut self, request: ClipboardImageBegin, receiver: &Arc<Mutex<Self>>) {
        self.clear();
        let ttl = Duration::from_millis(request.ttl());
        let deadline = Instant::now() + ttl;
        self.pending = Some(Pending {
            id: request.transfer_id,
            bytes: Vec::with_capacity(request.total_bytes),
            total: request.total_bytes,
            sha256: request.sha256,
            ttl,
            deadline,
        });
        let receiver = Arc::downgrade(receiver);
        self.timer = Some(tokio::spawn(async move {
            sleep_until(deadline).await;
            if let Some(receiver) = receiver.upgrade() {
                let mut receiver = receiver.lock().await;
                if receiver
                    .pending
                    .as_ref()
                    .is_some_and(|p| Instant::now() >= p.deadline)
                {
                    receiver.clear();
                }
            }
        }));
    }

    fn pending(&mut self, id: &str) -> io::Result<&mut Pending> {
        self.pending
            .as_mut()
            .filter(|p| p.id == id && Instant::now() < p.deadline)
            .ok_or_else(|| invalid("unknown or expired clipboard image transfer"))
    }

    pub(super) fn chunk(&mut self, request: ClipboardImageChunk) -> io::Result<()> {
        let result = self.pending(&request.transfer_id).and_then(|pending| {
            let first = pending.bytes.is_empty();
            decode(&request.data_base64, pending)?;
            if first && !pending.bytes.starts_with(PNG_MAGIC) {
                return Err(invalid(
                    "first clipboard image chunk must start with the PNG signature",
                ));
            }
            Ok(())
        });
        if result.is_err() {
            self.clear();
        }
        result
    }

    pub(super) async fn commit(
        &mut self,
        id: &str,
        user: &GuestUser,
    ) -> io::Result<(Vec<u8>, Duration)> {
        if let Err(error) = self.pending(id) {
            self.clear();
            return Err(error);
        }
        let pending = self.pending.take().expect("pending transfer checked");
        self.clear();
        if pending.bytes.len() != pending.total {
            return Err(invalid("clipboard image length does not match"));
        }
        let deadline = pending
            .deadline
            .min(Instant::now() + Duration::from_secs(2));
        timeout_at(deadline, verify_hash(user, &pending.bytes, &pending.sha256))
            .await
            .map_err(|_| invalid("clipboard image verification timed out"))??;
        Ok((pending.bytes, pending.ttl))
    }

    pub(super) fn clear(&mut self) {
        self.pending = None;
        if let Some(timer) = self.timer.take() {
            timer.abort();
        }
    }
}

impl Drop for Images {
    fn drop(&mut self) {
        self.clear();
    }
}

/// Decode standard padded Base64 directly into the single, pre-sized receive buffer.
fn decode(encoded: &str, pending: &mut Pending) -> io::Result<()> {
    let bad = || invalid("invalid clipboard image chunk");
    let len = encoded.len();
    if len == 0 || !len.is_multiple_of(4) || len > MAX_CLIPBOARD_IMAGE_CHUNK.div_ceil(3) * 4 {
        return Err(bad());
    }
    let padding = if encoded.ends_with("==") {
        2
    } else {
        usize::from(encoded.ends_with('='))
    };
    let count = len / 4 * 3 - padding;
    if count > MAX_CLIPBOARD_IMAGE_CHUNK || count > pending.total - pending.bytes.len() {
        return Err(invalid("clipboard image chunk exceeds its byte budget"));
    }
    let value = |byte| match byte {
        b'A'..=b'Z' => Ok(byte - b'A'),
        b'a'..=b'z' => Ok(byte - b'a' + 26),
        b'0'..=b'9' => Ok(byte - b'0' + 52),
        b'+' => Ok(62),
        b'/' => Ok(63),
        _ => Err(bad()),
    };
    let mut groups = encoded.as_bytes().chunks_exact(4);
    let last = groups.next_back().expect("at least one full group");
    for group in groups {
        let (a, b, c, d) = (
            value(group[0])?,
            value(group[1])?,
            value(group[2])?,
            value(group[3])?,
        );
        pending
            .bytes
            .extend([a << 2 | b >> 4, b << 4 | c >> 2, c << 6 | d]);
    }
    let (a, b) = (value(last[0])?, value(last[1])?);
    pending.bytes.push(a << 2 | b >> 4);
    if padding < 2 {
        let c = value(last[2])?;
        pending.bytes.push(b << 4 | c >> 2);
        if padding == 0 {
            pending.bytes.push(c << 6 | value(last[3])?);
        } else if c & 3 != 0 {
            return Err(bad());
        }
    } else if b & 15 != 0 {
        return Err(bad());
    }
    Ok(())
}

/// Coreutils is part of the Debian guest image. The fixed helper receives bytes
/// through stdin, runs as the guest user and has no access to the control channel.
async fn verify_hash(user: &GuestUser, bytes: &[u8], expected: &str) -> io::Result<()> {
    let mut child = user
        .command("/usr/bin/sha256sum", Spawn::default())?
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()?;
    let mut input = child.stdin.take().expect("piped stdin");
    let mut output = child.stdout.take().expect("piped stdout").take(69);
    let mut digest = Vec::with_capacity(69);
    tokio::try_join!(
        async {
            input.write_all(bytes).await?;
            drop(input);
            Ok(())
        },
        output.read_to_end(&mut digest),
    )?;
    if !child.wait().await?.success() || digest.strip_suffix(b"  -\n") != Some(expected.as_bytes())
    {
        return Err(invalid("clipboard image SHA-256 does not match"));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{linux::state::tests::Scratch, protocol::MAX_CLIPBOARD_IMAGE};

    const HASH: &str = "4c4b6a3be1314ab86138bef4314dde022e600960d8689a2c8f8631802d20dab6";
    const ENCODED_PNG_MAGIC: &str = "iVBORw0KGgo=";

    fn begin(id: &str, bytes: usize, sha256: &str) -> ClipboardImageBegin {
        ClipboardImageBegin {
            transfer_id: id.into(),
            total_bytes: bytes,
            sha256: sha256.into(),
            ttl_ms: None,
        }
    }

    fn chunk(id: &str, encoded: &str) -> ClipboardImageChunk {
        ClipboardImageChunk {
            transfer_id: id.into(),
            data_base64: encoded.into(),
        }
    }

    #[tokio::test]
    async fn enforces_payload_limits_and_discards_failed_chunks() {
        let pending = Arc::new(Mutex::new(Images::default()));
        for request in [
            chunk("png", "eHh4eHh4eHg="),
            chunk("png", "iVBORw0K"),
            chunk("png", "iVBORw0KGgp="),
            chunk("wrong", ENCODED_PNG_MAGIC),
            chunk("png", &"AAAA".repeat(MAX_CLIPBOARD_IMAGE_CHUNK.div_ceil(3))),
        ] {
            let mut receiver = pending.lock().await;
            receiver.begin(begin("png", MAX_CLIPBOARD_IMAGE, HASH), &pending);
            assert!(receiver.chunk(request).is_err());
            assert!(receiver.pending.is_none());
        }
        let mut receiver = pending.lock().await;
        receiver.begin(begin("png", 8, HASH), &pending);
        receiver.chunk(chunk("png", ENCODED_PNG_MAGIC)).unwrap();
        assert!(receiver.chunk(chunk("png", "AAAA")).is_err());
        assert!(receiver.pending.is_none());
    }

    #[tokio::test]
    async fn commit_checks_order_length_digest_and_replacement() {
        let scratch = Scratch::new("image-hash");
        let user = GuestUser::current(scratch.0.clone());
        let pending = Arc::new(Mutex::new(Images::default()));
        let mut receiver = pending.lock().await;
        assert!(receiver.commit("png", &user).await.is_err());
        receiver.begin(begin("old", 8, HASH), &pending);
        receiver.begin(begin("new", 8, HASH), &pending);
        assert!(receiver.commit("old", &user).await.is_err());
        for (total, hash) in [(9, HASH), (8, &"0".repeat(64))] {
            receiver.begin(begin("png", total, hash), &pending);
            receiver.chunk(chunk("png", ENCODED_PNG_MAGIC)).unwrap();
            assert!(receiver.commit("png", &user).await.is_err());
            assert!(receiver.pending.is_none());
        }
        receiver.begin(begin("png", 8, HASH), &pending);
        receiver.chunk(chunk("png", ENCODED_PNG_MAGIC)).unwrap();
        let (bytes, ttl) = receiver.commit("png", &user).await.unwrap();
        assert_eq!(bytes, PNG_MAGIC);
        assert_eq!(ttl, Duration::from_secs(30));
        assert!(receiver.commit("png", &user).await.is_err());
    }

    #[tokio::test]
    async fn pending_bytes_are_released_by_clear_and_expiry() {
        let pending = Arc::new(Mutex::new(Images::default()));
        {
            let mut receiver = pending.lock().await;
            receiver.begin(begin("png", 8, HASH), &pending);
            receiver.clear();
            assert!(receiver.chunk(chunk("png", ENCODED_PNG_MAGIC)).is_err());
            let mut request = begin("png", 8, HASH);
            request.ttl_ms = Some(1_000);
            receiver.begin(request, &pending);
        }
        let deadline = Instant::now() + Duration::from_secs(3);
        timeout_at(deadline, async {
            while pending.lock().await.pending.is_some() {
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
        })
        .await
        .unwrap();
    }
}
