import CCHCore
import Darwin
import Foundation

/// A single, explicitly requested test. No system proxy, URL cache, redirects or retries.
struct PluginConnectionTest: Sendable {
    enum Failure: Error {
        case stopped, offline, inactive, changed, interrupted, empty, unsupported, noMatch, incompatibleModel, invalidReply, timeout
        case http(Int, PluginHTTP.Unavailable?)

        var message: String {
            switch self {
            case .stopped: return "请先打开环境"
            case .offline: return "环境没联网，请先恢复联网"
            case .inactive: return "扩展还没准备好，请确认它正在运行"
            case .changed: return "环境或扩展已变化，请重新测试"
            case .interrupted: return "扩展连接中断，请检查服务和网络"
            case .empty: return "扩展没有可用模型，请先检查服务配置"
            case .unsupported: return "扩展不支持查询模型列表"
            case .noMatch: return "列表中没有匹配的 Claude 模型"
            case .incompatibleModel: return "无法确认扩展支持本机模型，原连接未变。请在 Claude Code 用 /model 改选，或检查 ANTHROPIC_MODEL。"
            case .invalidReply: return "扩展没有返回完整回答"
            case .timeout: return "测试超时，请检查扩展和网络"
            case .http(_, let reason?): return "503 · \(reason.message)"
            case .http(401, _), .http(403, _): return "没有访问权限，请检查服务授权"
            case .http(402, _): return "服务额度不足"
            case .http(429, _): return "请求受限，请检查额度或稍后重试"
            case .http(let code, _): return "请求失败（HTTP \(code)）"
            }
        }
    }

    let credential: PluginCredential
    let proxy: PluginLoopbackProxy
    let revision: UUID

    private static let toolName = "connection_check"

    func request(model: String? = nil, deadline: ContinuousClock.Instant) async throws -> Data {
        let socket = try PluginSocket(Darwin.socket(AF_INET, SOCK_STREAM, 0))
        @Sendable func finish() {
            socket.close()
            proxy.endProbe(socket, pluginID: credential.pluginID)
        }
        return try await withTaskCancellationHandler {
            defer { finish() }
            do {
                try Task.checkCancellation()
                return try await Task.detached {
                    try connect(socket, by: deadline)
                    // A closed/rebound port must never receive the credential.
                    try await proxy.bindProbe(socket, credential: credential, revision: revision, by: deadline)
                    let body: Data
                    if let model {
                        let schema: [String: Any] = ["type": "object", "properties": [String: String]()]
                        let tool: [String: Any] = ["name": Self.toolName, "description": "No operation.", "input_schema": schema]
                        body = try JSONSerialization.data(withJSONObject: [
                            "model": model, "stream": true, "max_tokens": 1024, "tools": [tool],
                            "messages": [["role": "user", "content": "只回复 OK"]]
                        ])
                    } else { body = Data() }
                    let line = model == nil ? "GET /v1/models" : "POST /v1/messages"
                    var headers = [PluginHTTP.Header("Host", "127.0.0.1:\(credential.hostPort)"),
                                   .init("Authorization", "Bearer " + credential.token),
                                   .init("Anthropic-Version", "2023-06-01"), .init("Connection", "close")]
                    if model != nil {
                        headers += [.init("Content-Type", "application/json"), .init("Accept", "text/event-stream"),
                                    .init("Content-Length", String(body.count))]
                    }
                    try socket.write(PluginHTTP.serialize(line + " HTTP/1.1", headers) + body, by: deadline)
                    return try Self.read(PluginSocketReader(socket), listing: model == nil, by: deadline)
                }.value
            } catch let failure as Failure { throw failure }
            catch PluginSocket.Failure.timeout { throw Failure.timeout }
            catch {
                try Task.checkCancellation()
                throw Failure.interrupted
            }
        } onCancel: { finish() }
    }

    private func connect(_ socket: PluginSocket, by deadline: ContinuousClock.Instant) throws {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = credential.hostPort.bigEndian
        address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
        let connected = try socket.withFD { fd in
            try withUnsafePointer(to: &address) {
                try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    if Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 { return true }
                    guard errno == EINPROGRESS else { throw Failure.inactive }
                    return false
                }
            }
        }
        if connected { return }
        while ContinuousClock.now < deadline {
            var pollFD = pollfd(fd: try socket.withFD { $0 }, events: Int16(POLLOUT), revents: 0)
            guard poll(&pollFD, 1, 50) > 0 else { continue }
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard try socket.withFD({ getsockopt($0, SOL_SOCKET, SO_ERROR, &error, &length) }) == 0,
                  error == 0 else { throw Failure.inactive }
            return
        }
        throw Failure.timeout
    }

    // Only the proxy's normalized fixed-length and chunked responses are accepted.
    private static func read(_ reader: PluginSocketReader, listing: Bool, by deadline: ContinuousClock.Instant) throws -> Data {
        let line = try reader.httpLine(limit: PluginHTTP.maxHead, by: deadline)
        let headers = try reader.headers(budget: PluginHTTP.maxHead, by: deadline)
        func header(_ name: String) -> String? { headers.first { $0.name == name }?.ascii }
        guard let code = Int(String(decoding: line.dropFirst(9).prefix(3), as: UTF8.self)) else { throw Failure.invalidReply }
        if code == 503 || code == 502 {
            if let reason = header(PluginHTTP.Unavailable.header) {
                throw Failure.http(503, PluginHTTP.Unavailable(rawValue: reason) ?? .unknown)
            }
            if code == 503 { throw Failure.http(code, .upstream) }
        }
        if listing && [404, 405, 501].contains(code) { throw Failure.unsupported }
        guard code == 200 else { throw Failure.http(code, nil) }
        let type = header("content-type")?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased()
        guard type == (listing ? "application/json" : "text/event-stream") else {
            throw listing ? Failure.unsupported : Failure.invalidReply
        }
        let limit = listing ? 1024 * 1024 : 128 * 1024
        switch try PluginHTTP.Framing(headers) {
        case .length(let n) where n <= limit: return try reader.readExactly(n, by: deadline)
        case .chunked:
            var result = Data()
            while true {
                let size = try PluginHTTP.chunkSize(reader.httpLine(limit: 1024, by: deadline))
                guard size <= limit - result.count else { throw Failure.invalidReply }
                result += try reader.readExactly(size, by: deadline)
                guard try reader.readExactly(2, by: deadline) == Data([13, 10]) else { throw Failure.invalidReply }
                if size == 0 { return result }
            }
        default: throw Failure.invalidReply
        }
    }

    static func chooseModel(_ data: Data, preference: PluginHostActivation.ModelPreference? = nil) throws -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], object["error"] == nil,
              let rows = object["data"] as? [[String: Any]] else { throw Failure.unsupported }
        guard !rows.isEmpty else { throw Failure.empty }
        let candidates = rows.compactMap { row -> (String, String, [Int])? in
            guard let id = row["id"] as? String, id.utf8.count <= 128,
                  id.range(of: #"^(?:[a-zA-Z0-9_-]+/)*claude-(?:[0-9]{1,3}(?:[.-][0-9]{1,3})?-)?(?:sonnet|haiku|opus|fable)(?:-[0-9]{1,3}(?:[.-][0-9]{1,3})?)?(?:-[0-9]{8})?\z"#,
                           options: .regularExpression) != nil,
                  let name = id.split(separator: "/").last else { return nil }
            let parts = name.split { $0 == "-" || $0 == "." }.dropFirst()
            guard let family = parts.first(where: { Int($0) == nil }) else { return nil }
            let numbers = parts.compactMap { Int($0) }
            let dated = parts.last?.count == 8 && parts.last.flatMap({ Int($0) }) != nil
            let version = numbers.dropLast(dated ? 1 : 0)
            guard version.count <= 2 else { return nil }
            let rank = [version.first ?? 0, version.dropFirst().first ?? 0, dated ? (numbers.last ?? 0) : 0]
            return (id, String(family), rank)
        }
        if let preference {
            if preference.hasSelection || !preference.canInitialize {
                guard let match = candidates.first(where: { preference.accepts($0.0) }) else {
                    throw Failure.incompatibleModel
                }
                return match.0
            }
            let defaultID = PluginHostActivation.ModelPreference.defaultID
            if candidates.contains(where: { $0.0 == defaultID }) { return defaultID }
        }
        for family in ["sonnet", "haiku", "opus", "fable"] {
            let matches = candidates.filter { $0.1 == family }
            if let best = matches.max(by: {
                $0.2 == $1.2 ? $0.0 > $1.0 : $0.2.lexicographicallyPrecedes($1.2)
            }) { return best.0 }
        }
        throw Failure.noMatch
    }

    /// Never infer success from HTTP 200, text alone, or an unclosed stream.
    static func verifyAnswer(_ data: Data) throws {
        guard let raw = String(data: data, encoding: .utf8) else { throw Failure.invalidReply }
        let input = raw.replacingOccurrences(of: "\r\n", with: "\n")
        guard input.hasSuffix("\n\n") else { throw Failure.invalidReply }
        enum State { case initial, message, thinking, redacted, text, tool, closed, answered, done }
        var state = State.initial
        var text = ""
        var toolInput = ""
        var usedTool = false
        var index = 0
        for frame in input.components(separatedBy: "\n\n") {
            let lines = frame.split(separator: "\n").filter { !$0.hasPrefix(":") }
            if lines.isEmpty { continue }
            let payload = lines.filter { $0.hasPrefix("data:") }.map { $0.dropFirst(5) }.joined(separator: "\n")
            guard let obj = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
                  obj["error"] == nil, let type = obj["type"] as? String,
                  lines.filter({ $0.hasPrefix("event:") }).allSatisfy({ $0.dropFirst(6).trimmingCharacters(in: .whitespaces) == type })
            else { throw Failure.invalidReply }
            let delta = obj["delta"] as? [String: Any]
            switch (state, type) {
            case (_, "ping"): continue
            case (.initial, "message_start"):
                guard let message = obj["message"] as? [String: Any], message["role"] as? String == "assistant",
                      message["error"] == nil else { throw Failure.invalidReply }
                state = .message
            case (.message, "content_block_start"), (.closed, "content_block_start"):
                guard !usedTool, obj["index"] as? Int == index,
                      let block = obj["content_block"] as? [String: Any] else { throw Failure.invalidReply }
                switch block["type"] as? String {
                case "thinking": state = .thinking
                case "redacted_thinking": state = .redacted
                case "text":
                    text += block["text"] as? String ?? ""
                    state = .text
                case "tool_use":
                    guard block["name"] as? String == toolName,
                          let id = block["id"] as? String, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          let input = block["input"] as? [String: Any], input.isEmpty else { throw Failure.invalidReply }
                    usedTool = true
                    state = .tool
                default: throw Failure.invalidReply
                }
            case (.thinking, "content_block_delta"):
                guard obj["index"] as? Int == index, let kind = delta?["type"] as? String,
                      kind == "thinking_delta" || kind == "signature_delta" else { throw Failure.invalidReply }
            case (.text, "content_block_delta"):
                guard obj["index"] as? Int == index, delta?["type"] as? String == "text_delta",
                      let part = delta?["text"] as? String else { throw Failure.invalidReply }
                text += part
            case (.tool, "content_block_delta"):
                guard obj["index"] as? Int == index, delta?["type"] as? String == "input_json_delta",
                      let part = delta?["partial_json"] as? String else { throw Failure.invalidReply }
                toolInput += part
            case (.text, "content_block_stop"), (.tool, "content_block_stop"),
                 (.thinking, "content_block_stop"), (.redacted, "content_block_stop"):
                guard obj["index"] as? Int == index else { throw Failure.invalidReply }
                if usedTool && !toolInput.isEmpty {
                    guard let input = try? JSONSerialization.jsonObject(with: Data(toolInput.utf8)) as? [String: Any],
                          input.isEmpty else { throw Failure.invalidReply }
                }
                index += 1
                state = .closed
            case (.closed, "message_delta"):
                let stop = delta?["stop_reason"] as? String
                if usedTool {
                    guard stop == "tool_use" else { throw Failure.invalidReply }
                } else {
                    text = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty, stop == "end_turn" || (stop == "max_tokens" && text == "OK")
                    else { throw Failure.invalidReply }
                }
                state = .answered
            case (.answered, "message_stop"): state = .done
            default: throw Failure.invalidReply
            }
        }
        guard state == .done else { throw Failure.invalidReply }
    }
}
