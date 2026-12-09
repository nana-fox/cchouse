import CryptoKit
import Foundation

/// The byte-level tree_sha256 format shared with the guest (§4.4).
public enum PluginTreeDigest {
    public enum Contents: Sendable {
        case directory
        case file(length: Int, sha256: String, executable: Bool)
    }

    public struct Node: Sendable {
        public let path: String
        public let contents: Contents

        public init(_ path: String, contents: Contents) {
            self.path = path
            self.contents = contents
        }
    }

    /// The caller supplies one node for each explicit or implicit path, excluding the root.
    public static func digest(_ nodes: [Node]) -> String {
        var hash = SHA256()
        for node in nodes.sorted(by: { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }) {
            let fields: [String]
            switch node.contents {
            case .directory:
                fields = ["d", node.path, "0555", "0", ""]
            case .file(let length, let sha256, let executable):
                fields = ["f", node.path, executable ? "0555" : "0444", String(length), sha256]
            }
            hash.update(data: Data((fields.joined(separator: "\0") + "\n").utf8))
        }
        return hex(hash.finalize())
    }

    public static func hex(_ digest: SHA256Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}
