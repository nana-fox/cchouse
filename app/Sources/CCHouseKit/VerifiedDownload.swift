import CCHCore
import CryptoKit
import Darwin
import Foundation

/// File operations shared by the two PluginHTTPS consumers. The caller decides
/// whether a complete staged file can be reused or must be downloaded again.
enum VerifiedDownload {
    static func openPartial(_ name: String, in directory: PluginDirectory) throws -> FileHandle {
        try directory.openRegular(name, flags: O_RDWR, mode: 0o600) ?? directory.createFile(name)
    }

    static func resumeOffset(staged: Int64, size: UInt64) -> Int {
        staged > 0 && staged < size ? Int(staged) : 0
    }

    /// Never hash or copy past the limit. Keep short reads distinguishable from
    /// overruns so callers can report the actual digest after checking metadata.
    static func hash(_ file: FileHandle, limit: UInt64, copyingTo output: FileHandle? = nil,
                     checkChunk: () throws -> Void = {}) throws -> (bytes: UInt64, sha256: String)? {
        try file.seek(toOffset: 0)
        var hash = SHA256()
        var bytes: UInt64 = 0
        while let piece = try autoreleasepool(invoking: { try file.read(upToCount: 1024 * 1024) }), !piece.isEmpty {
            try checkChunk()
            bytes += UInt64(piece.count)
            guard bytes <= limit else { return nil }
            hash.update(data: piece)
            try output?.write(contentsOf: piece)
        }
        return (bytes, PluginTreeDigest.hex(hash.finalize()))
    }
}
