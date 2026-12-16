//! SHA-256 digests as lowercase 64-character hex, matching `sha256sum` output.

#[cfg(target_os = "linux")]
use std::io::{self, Read};

use sha2::{Digest, Sha256};

pub(crate) fn sha256_hex(data: &[u8]) -> String {
    hex(Sha256::digest(data).as_slice())
}

/// Streams `reader` to its end without holding the whole input in memory.
#[cfg(target_os = "linux")]
pub(crate) fn sha256_reader(mut reader: impl Read) -> io::Result<String> {
    let mut hasher = Sha256::new();
    let mut buffer = [0u8; 64 * 1024];
    loop {
        match reader.read(&mut buffer) {
            Ok(0) => return Ok(hex(hasher.finalize().as_slice())),
            Ok(read) => hasher.update(&buffer[..read]),
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
    }
}

fn hex(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        out.push(HEX[usize::from(byte >> 4)] as char);
        out.push(HEX[usize::from(byte & 0x0f)] as char);
    }
    out
}

#[cfg(all(test, target_os = "linux"))]
mod tests {
    use super::*;

    #[test]
    fn streaming_digest_matches_the_slice_digest_across_buffer_boundaries() {
        for len in [0, 55, 64, 64 * 1024, 64 * 1024 + 1, 1_000_000] {
            let input = vec![b'a'; len];
            assert_eq!(sha256_reader(input.as_slice()).unwrap(), sha256_hex(&input));
        }
        assert_eq!(
            sha256_reader(vec![b'a'; 1_000_000].as_slice()).unwrap(),
            "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"
        );
    }
}
