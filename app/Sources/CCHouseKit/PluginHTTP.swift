import CCHCore
import Foundation

/// HTTP framing for the loopback proxy. Parsed header values retain their original bytes.
enum PluginHTTP {
    static let maxHead = 16 * 1024
    static let maxRequest = 8 * 1024 * 1024
    static let maxResponse = 32 * 1024 * 1024

    enum Unavailable: String, Sendable {
        case stopped, offline, inactive, switching, upstream, unsupportedResponse = "unsupported_response", unknown

        var message: String {
            switch self {
            case .stopped: return "cchouse 拦截，环境没开机"
            case .offline: return "cchouse 拦截，环境没联网"
            case .inactive: return "cchouse 拦截，扩展没运行"
            case .switching: return "cchouse 拦截，正在切换"
            case .upstream: return "上游返回"
            case .unsupportedResponse: return "上游返回，响应格式不支持"
            case .unknown: return "来源未知"
            }
        }

        static let header = "x-cchouse-reason"
    }

    enum Failure: Int, Error {
        case badRequest = 400, unauthorized = 401, forbidden = 403, notFound = 404, method = 405
        case tooLarge = 413, expectation = 417, misdirected = 421, tooMany = 429
        case badGateway = 502, unavailable = 503, timeout = 504

        var code: String {
            switch self {
            case .badRequest: return "bad_request"
            case .unauthorized: return "unauthorized"
            case .forbidden: return "forbidden"
            case .notFound: return "not_found"
            case .method: return "method_not_allowed"
            case .tooLarge: return "too_large"
            case .expectation: return "expectation_failed"
            case .misdirected: return "misdirected"
            case .tooMany: return "too_many"
            case .badGateway: return "bad_gateway"
            case .unavailable: return "unavailable"
            case .timeout: return "timeout"
            }
        }

        func wire(head: Bool, reason: Unavailable? = nil) -> Data {
            let body = reason.map { #"{"error":"unavailable","source":"cchouse","reason":"\#($0.rawValue)"}"# } ?? "{\"error\":\"\(code)\"}"
            var headers = [Header("Content-Type", "application/json"), Header("Connection", "close")]
            if let reason { headers.append(Header(Unavailable.header, reason.rawValue)) }
            if !head { headers.append(Header("Content-Length", String(body.utf8.count))) }
            if self == .unauthorized { headers.append(Header("WWW-Authenticate", "Bearer")) }
            var data = serialize("HTTP/1.1 \(rawValue) \(code)", headers)
            if !head { data.append(contentsOf: body.utf8) }
            return data
        }
    }

    struct Header {
        let name: String
        let value: Data

        init(_ name: String, _ value: String) {
            self.name = name
            self.value = Data(value.utf8)
        }

        init(line: Data) throws {
            guard let colon = line.firstIndex(of: 58), colon != line.startIndex,
                  line[..<colon].allSatisfy(tokenBytes.contains) else { throw Failure.badRequest }
            name = String(decoding: line[..<colon], as: UTF8.self).lowercased()
            let raw = line[line.index(after: colon)...]
            guard validFieldBytes(raw) else { throw Failure.badRequest }
            value = trimOWS(raw)
        }

        var ascii: String? { String(data: value, encoding: .ascii) }
    }

    enum Framing: Equatable {
        case none, length(Int), chunked

        init(_ headers: [Header]) throws {
            let lengths = headers.filter { $0.name == "content-length" }
            let transfers = headers.filter { $0.name == "transfer-encoding" }
            guard lengths.count <= 1, transfers.count <= 1, lengths.isEmpty || transfers.isEmpty else {
                throw Failure.badRequest
            }
            if let length = lengths.first {
                guard !length.value.isEmpty, length.value.allSatisfy({ (48...57).contains($0) }),
                      let digits = length.ascii else { throw Failure.badRequest }
                // A decimal that cannot fit Int is still larger than any accepted body.
                self = .length(Int(digits) ?? Int.max)
            } else if let transfer = transfers.first {
                guard transfer.ascii?.lowercased() == "chunked" else { throw Failure.badRequest }
                self = .chunked
            } else {
                self = .none
            }
        }
    }

    struct RequestLine {
        let method: String
        let target: String
        var isHead: Bool { method == "HEAD" }

        init(_ bytes: Data) throws {
            let parts = bytes.split(separator: 32, omittingEmptySubsequences: false)
            guard parts.count == 3, !parts[0].isEmpty, parts[0].allSatisfy(tokenBytes.contains),
                  parts[2].elementsEqual("HTTP/1.1".utf8),
                  parts[1].first == 47,
                  parts[1].allSatisfy({ (33...126).contains($0) }),
                  let method = String(data: parts[0], encoding: .ascii),
                  !["CONNECT", "TRACE", "OPTIONS"].contains(method) else { throw Failure.badRequest }
            self.method = method
            target = String(decoding: parts[1], as: UTF8.self)
        }
    }

    struct Request {
        let framing: Framing
        let close: Bool
        let continueExpected: Bool
        let upstreamHead: Data

        init(line: RequestLine, headers: [Header], port: UInt16, token: String,
             policy: PluginManifest.HTTP) throws {
            framing = try Framing(headers)
            if case .length(let n) = framing, n > 0, line.method == "GET" || line.isHead {
                throw Failure.badRequest
            }
            let hosts = headers.filter { $0.name == "host" }
            guard hosts.count == 1, let host = hosts[0].ascii?.lowercased(),
                  host == "127.0.0.1:\(port)" || host == "localhost:\(port)" else { throw Failure.misdirected }
            let connection = try connectionNames(headers)
            guard connection.isSubset(of: ["close", "keep-alive"]) else { throw Failure.badRequest }
            close = connection.contains("close")
            let forbidden: Set<String> = ["upgrade", "http2-settings", "te", "origin", "referer", "forwarded", "via"]
            guard !headers.contains(where: {
                forbidden.contains($0.name) || ["sec-", "proxy-", "x-forwarded-"].contains(where: $0.name.hasPrefix)
            }) else { throw Failure.forbidden }

            let expects = headers.filter { $0.name == "expect" }
            guard expects.isEmpty || (expects.count == 1 && expects[0].ascii?.lowercased() == "100-continue")
            else { throw Failure.expectation }
            continueExpected = !expects.isEmpty
            let auth = headers.filter { $0.name == "authorization" }
            guard auth.count <= 1 else { throw Failure.badRequest }
            guard let bearer = auth.first?.ascii, bearer.utf8.count == 55,
                  bearer.prefix(7).lowercased() == "bearer ", matchesToken(bearer.dropFirst(7), token)
            else { throw Failure.unauthorized }

            let target = line.target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            let path = String(target.first ?? "")
            guard PluginRules.validHTTPPath(path, maxBytes: maxHead),
                  target.count == 1 || validQuery(target[1]) else { throw Failure.badRequest }
            guard policy.methods.contains(line.method) else { throw Failure.method }
            guard policy.pathPrefixes.contains(where: path.hasPrefix) else { throw Failure.notFound }
            if case .length(let size) = framing, size > maxRequest { throw Failure.tooLarge }

            let allowed = Set(["accept", "content-type", "cache-control", "last-event-id", "user-agent", "x-request-id"]
                + policy.extraRequestHeaders)
            var retained = headers.filter { allowed.contains($0.name) }
            retained += [Header("Host", "localhost"), Header("Accept-Encoding", "identity"), Header("Connection", "close")]
            switch framing {
            case .none: break
            case .length(let size): retained.append(Header("Content-Length", String(size)))
            case .chunked: retained.append(Header("Transfer-Encoding", "chunked"))
            }
            upstreamHead = serialize("\(line.method) \(line.target) HTTP/1.1", retained)
        }
    }

    struct Response {
        enum Body { case none, fixed(Int), chunked, untilEOF }
        let status: Int
        let interim: Bool
        let sse: Bool
        let body: Body
        let head: Data
        let requiresEmptyBody: Bool

        init(line: Data, headers: [Header], isHead: Bool, close: Bool, policy: PluginManifest.HTTP) throws {
            let fields = line.split(separator: 32, maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count == 3, fields[0].elementsEqual("HTTP/1.1".utf8),
                  fields[1].count == 3, fields[1].allSatisfy({ (48...57).contains($0) }),
                  let code = Int(String(decoding: fields[1], as: UTF8.self)), (100...599).contains(code),
                  validFieldBytes(fields[2]), code != 101, !(300...399).contains(code),
                  !headers.contains(where: { $0.name == "upgrade" }) else { throw Failure.badGateway }
            let framing = try Framing(headers)
            status = code
            interim = code < 200
            if interim || code == 204 {
                guard framing == .none else { throw Failure.badGateway }
            }

            let dynamic = try connectionNames(headers)
            let types = headers.filter { $0.name == "content-type" }
            let type = types.first?.ascii?.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
                .first?.trimmingCharacters(in: CharacterSet(charactersIn: " \t")).lowercased()
            guard interim || (types.count <= 1
                  && (types.isEmpty || type.map(policy.responseTypes.contains) == true))
            else { throw Failure.badGateway }

            sse = !isHead && !interim && code != 204 && framing != .length(0) && type == "text/event-stream"
            let fixedForbidden: Set<String> = [
                "connection", "keep-alive", "te", "trailer", "transfer-encoding", "upgrade", "set-cookie", "set-cookie2",
                "location", "content-location", "refresh", "alt-svc", "strict-transport-security", "www-authenticate",
                "content-length", "cache-control", "x-content-type-options", "authorization", "cookie", "x-api-key"
            ]
            var retained = headers.filter {
                !dynamic.contains($0.name) && !fixedForbidden.contains($0.name) && $0.name != Unavailable.header
                    && !$0.name.hasPrefix("proxy-") && !$0.name.hasPrefix("access-control-")
            }
            if code == 204 || interim {
                body = .none
            } else if isHead {
                body = .none
                if !dynamic.contains("content-length"), let length = headers.first(where: { $0.name == "content-length" }) {
                    retained.append(length)
                }
            } else {
                switch framing {
                case .length(let n):
                    guard sse || n <= maxResponse else { throw Failure.badGateway }
                    if dynamic.contains("content-length") {
                        // Consume by the original framing and emit a newly framed response.
                        retained.append(Header("Transfer-Encoding", "chunked"))
                    } else {
                        retained.append(Header("Content-Length", String(n)))
                    }
                    body = .fixed(n)
                case .chunked:
                    retained.append(Header("Transfer-Encoding", "chunked"))
                    body = .chunked
                case .none:
                    retained.append(Header("Transfer-Encoding", "chunked"))
                    body = .untilEOF
                }
            }
            if case .length(let n) = framing, !interim, !isHead, n > 0, type == nil { throw Failure.badGateway }
            requiresEmptyBody = !interim && !isHead && code != 204 && type == nil && (framing == .none || framing == .chunked)
            retained += [Header("Cache-Control", "no-store"), Header("X-Content-Type-Options", "nosniff")]
            if close { retained.append(Header("Connection", "close")) }
            head = serialize("HTTP/1.1 \(code) ", retained)
            reframeFixed = dynamic.contains("content-length")
        }

        let reframeFixed: Bool
    }

    static func serialize(_ start: String, _ headers: [Header]) -> Data {
        var data = Data("\(start)\r\n".utf8)
        for header in headers {
            data.append(contentsOf: "\(header.name): ".utf8)
            data.append(header.value)
            data.append(contentsOf: [13, 10])
        }
        data.append(contentsOf: [13, 10])
        return data
    }

    static func chunk(_ data: Data) -> Data {
        var frame = Data("\(String(data.count, radix: 16))\r\n".utf8)
        frame.append(data)
        frame.append(contentsOf: [13, 10])
        return frame
    }

    static let endChunks = Data("0\r\n\r\n".utf8)
    static let tokenBytes = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789!#$%&'*+-.^_\u{60}|~".utf8)

    static func validToken(_ token: String) -> Bool {
        let bytes = token.utf8
        return bytes.count == 48 && token.hasPrefix(PluginHostActivation.tokenPrefix) && bytes.dropFirst(5).allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    private static func matchesToken(_ supplied: Substring, _ stored: String) -> Bool {
        let token = String(supplied)
        guard validToken(token), stored.utf8.count == 48 else { return false }
        var differences: UInt8 = 0
        for (lhs, rhs) in zip(token.utf8, stored.utf8) { differences |= lhs ^ rhs }
        return differences == 0
    }

    private static func validFieldBytes(_ bytes: Data) -> Bool {
        bytes.allSatisfy { $0 == 9 || ($0 >= 32 && $0 != 127) }
    }

    private static func trimOWS(_ bytes: Data) -> Data {
        Data(bytes.drop(while: { $0 == 32 || $0 == 9 }).reversed().drop(while: { $0 == 32 || $0 == 9 }).reversed())
    }

    private static func connectionNames(_ headers: [Header]) throws -> Set<String> {
        var names = Set<String>()
        for header in headers where header.name == "connection" {
            for raw in header.value.split(separator: 44, omittingEmptySubsequences: false) {
                let name = trimOWS(raw)
                guard !name.isEmpty, name.allSatisfy(tokenBytes.contains) else { throw Failure.badRequest }
                names.insert(String(decoding: name, as: UTF8.self).lowercased())
            }
        }
        return names
    }

    private static func validQuery(_ query: Substring) -> Bool {
        let bytes = Array(query.utf8)
        guard bytes.count <= 4096 else { return false }
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~!$&'()*+,;=:@/?".utf8)
        var index = 0
        while index < bytes.count {
            if bytes[index] == 37 {
                guard index + 2 < bytes.count, hex(bytes[index + 1]), hex(bytes[index + 2]) else { return false }
                index += 3
            } else {
                guard allowed.contains(bytes[index]) else { return false }
                index += 1
            }
        }
        return true
    }

    private static func hex(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
    }

    static func chunkSize(_ line: Data) throws -> Int {
        let bytes = Array(line)
        var index = bytes.prefix(while: hex).count
        guard index > 0, let count = Int(String(decoding: bytes[..<index], as: UTF8.self), radix: 16)
        else { throw Failure.badRequest }
        // Validate chunk extensions as tokens or quoted strings before dropping them.
        func whitespace() {
            while index < bytes.count, bytes[index] == 9 || bytes[index] == 32 { index += 1 }
        }
        func token() -> Bool {
            let start = index
            while index < bytes.count, tokenBytes.contains(bytes[index]) { index += 1 }
            return index > start
        }
        while index < bytes.count {
            whitespace()
            guard index < bytes.count, bytes[index] == 59 else { throw Failure.badRequest }
            index += 1
            whitespace()
            guard token() else { throw Failure.badRequest }
            let endOfName = index
            whitespace()
            if index < bytes.count, bytes[index] == 61 {
                index += 1
                whitespace()
                if index < bytes.count, bytes[index] == 34 {
                    index += 1
                    while index < bytes.count, bytes[index] != 34 {
                        if bytes[index] == 92 { index += 1 }
                        guard index < bytes.count, bytes[index] == 9 || bytes[index] >= 32 && bytes[index] != 127
                        else { throw Failure.badRequest }
                        index += 1
                    }
                    guard index < bytes.count else { throw Failure.badRequest }
                    index += 1
                } else if !token() {
                    throw Failure.badRequest
                }
            } else {
                index = endOfName
            }
        }
        return count
    }
}
