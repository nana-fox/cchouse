import CryptoKit
import Foundation

package struct SignedIndexEnvelope: Decodable {
    package enum Failure: Error { case invalidDocument, invalidSignature }

    package let payload: Data
    private let signatures: [Signature]

    var hasUniqueKeyIDs: Bool { Set(signatures.map(\.keyID)).count == signatures.count }

    private enum CodingKeys: String, CodingKey, CaseIterable { case payload, signatures }

    package init(from decoder: Decoder) throws {
        let fields = try PluginJSON.closed(decoder, keys: CodingKeys.self)
        guard let payload = Self.decodeBase64URL(try fields.decode(String.self, forKey: .payload)) else {
            throw Failure.invalidDocument
        }
        self.payload = payload
        signatures = try fields.decode([Signature].self, forKey: .signatures)
        guard (1...4).contains(signatures.count) else { throw Failure.invalidDocument }
    }

    private struct Signature: Decodable {
        let keyID: String
        let bytes: Data

        private enum CodingKeys: String, CodingKey, CaseIterable { case keyID = "key_id", sig }

        init(from decoder: Decoder) throws {
            let fields = try PluginJSON.closed(decoder, keys: CodingKeys.self)
            keyID = try fields.decode(String.self, forKey: .keyID)
            let encoded = try fields.decode(String.self, forKey: .sig)
            guard keyID.wholeMatch(of: #/[0-9a-f]{16}/#) != nil,
                  let bytes = decodeBase64URL(encoded), bytes.count == 64 else { throw Failure.invalidDocument }
            self.bytes = bytes
        }
    }

    package func verifiedPayload<T: Decodable>(_ type: T.Type, version: KeyPath<T, Int>, domain: String,
                                               keys: [Curve25519.Signing.PublicKey], limit: Int) throws -> T {
        func validSignature(_ version: Int) -> Bool {
            let message = Data("\(domain)-v\(version)\0".utf8) + payload
            return keys.contains { key in
                let id = Self.keyID(key)
                return signatures.contains { $0.keyID == id && key.isValidSignature($0.bytes, for: message) }
            }
        }

        // Authenticate the raw bytes before decoding, then bind the declared version to its signature.
        let validV1 = validSignature(1)
        let validV2 = validSignature(2)
        guard validV1 || validV2 else { throw Failure.invalidSignature }
        let document = try PluginJSON.decode(type, from: payload, limit: limit)
        let declared = document[keyPath: version]
        guard (declared == 1 && validV1) || (declared == 2 && validV2) else { throw Failure.invalidSignature }
        return document
    }

    static func keyID(_ key: Curve25519.Signing.PublicKey) -> String {
        String(PluginTreeDigest.hex(SHA256.hash(data: key.rawRepresentation)).prefix(16))
    }

    static func base64URL(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func decodeBase64URL(_ value: String) -> Data? {
        guard !value.isEmpty, value.utf8.allSatisfy({
            switch $0 {
            case 45, 48...57, 65...90, 95, 97...122: return true
            default: return false
            }
        }) else { return nil }
        let base64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = String(repeating: "=", count: (4 - value.utf8.count % 4) % 4)
        guard let bytes = Data(base64Encoded: base64 + padding), base64URL(bytes) == value else { return nil }
        return bytes
    }

    package static func date(_ text: String) -> Date? {
        guard text.wholeMatch(of: #/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z/#) != nil else { return nil }
        let formatter = ISO8601DateFormatter()
        guard let date = formatter.date(from: text), formatter.string(from: date) == text else { return nil }
        return date
    }
}
