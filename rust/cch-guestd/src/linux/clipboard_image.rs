use std::{io, sync::Arc, time::Duration};

use base64::{Engine, engine::general_purpose::STANDARD};
use tokio::{
    sync::Mutex,
    task::JoinHandle,
    time::{Instant, sleep_until},
};

use super::digest::sha256_hex;
use crate::protocol::{
    ClipboardImageBegin, ClipboardImageChunk, MAX_CLIPBOARD_IMAGE_CHUNK, invalid,
};

const PNG_MAGIC: &[u8] = b"\x89PNG\r\n\x1a\n";
/// Upper bound on verifying one committed image, in addition to its upload TTL.
const VERIFY_BUDGET: Duration = Duration::from_secs(2);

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

    pub(super) fn commit(&mut self, id: &str) -> io::Result<(Vec<u8>, Duration)> {
        self.commit_with(id, sha256_hex)
    }

    fn commit_with(
        &mut self,
        id: &str,
        digest: impl FnOnce(&[u8]) -> String,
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
        // At most MAX_CLIPBOARD_IMAGE bytes are hashed in process; no helper sees the image.
        // Verification must finish before the upload expires and within its own budget.
        let deadline = pending.deadline.min(Instant::now() + VERIFY_BUDGET);
        let matches = digest(&pending.bytes) == pending.sha256;
        if Instant::now() >= deadline {
            return Err(invalid("clipboard image verification timed out"));
        }
        if !matches {
            return Err(invalid("clipboard image SHA-256 does not match"));
        }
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
    // The standard engine rejects non-canonical padding and non-zero trailing bits, and
    // decode_slice never writes past the exact decoded length, so the buffer never regrows.
    let start = pending.bytes.len();
    pending.bytes.resize(start + count, 0);
    match STANDARD.decode_slice(encoded, &mut pending.bytes[start..]) {
        Ok(written) if written == count => Ok(()),
        _ => {
            pending.bytes.truncate(start);
            Err(bad())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::MAX_CLIPBOARD_IMAGE;
    use tokio::time::timeout_at;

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
        let pending = Arc::new(Mutex::new(Images::default()));
        let mut receiver = pending.lock().await;
        assert!(receiver.commit("png").is_err());
        receiver.begin(begin("old", 8, HASH), &pending);
        receiver.begin(begin("new", 8, HASH), &pending);
        assert!(receiver.commit("old").is_err());
        for (total, hash) in [(9, HASH), (8, &"0".repeat(64))] {
            receiver.begin(begin("png", total, hash), &pending);
            receiver.chunk(chunk("png", ENCODED_PNG_MAGIC)).unwrap();
            assert!(receiver.commit("png").is_err());
            assert!(receiver.pending.is_none());
        }
        receiver.begin(begin("png", 8, HASH), &pending);
        receiver.chunk(chunk("png", ENCODED_PNG_MAGIC)).unwrap();
        let (bytes, ttl) = receiver.commit("png").unwrap();
        assert_eq!(bytes, PNG_MAGIC);
        assert_eq!(ttl, Duration::from_secs(30));
        assert!(receiver.commit("png").is_err());
    }

    #[tokio::test]
    async fn commit_fails_when_the_deadline_passes_during_hashing() {
        let pending = Arc::new(Mutex::new(Images::default()));
        let mut receiver = pending.lock().await;
        // The upload TTL expires while the digest is computed.
        let mut request = begin("png", 8, HASH);
        request.ttl_ms = Some(1_000);
        receiver.begin(request, &pending);
        receiver.chunk(chunk("png", ENCODED_PNG_MAGIC)).unwrap();
        let slow = |bytes: &[u8]| {
            std::thread::sleep(Duration::from_millis(1_100));
            sha256_hex(bytes)
        };
        assert!(receiver.commit_with("png", slow).is_err());
        assert!(receiver.pending.is_none());

        // The verify budget is exhausted although the upload TTL is still open.
        receiver.begin(begin("png", 8, HASH), &pending);
        receiver.chunk(chunk("png", ENCODED_PNG_MAGIC)).unwrap();
        let slower = |bytes: &[u8]| {
            std::thread::sleep(VERIFY_BUDGET + Duration::from_millis(100));
            sha256_hex(bytes)
        };
        assert!(receiver.commit_with("png", slower).is_err());
        assert!(receiver.pending.is_none());

        receiver.begin(begin("png", 8, HASH), &pending);
        receiver.chunk(chunk("png", ENCODED_PNG_MAGIC)).unwrap();
        assert!(receiver.commit_with("png", sha256_hex).is_ok());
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
