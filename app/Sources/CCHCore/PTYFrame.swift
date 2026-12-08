import Foundation

/// vsock 1025 / control.sock attach frames: `[type u8][len u32 BE][payload]` (guest-vsock.md §3).
public struct PTYFrame: Equatable, Sendable {
    public enum Kind: UInt8, Sendable {
        case open = 0x01, data = 0x02, resize = 0x03, exit = 0x04, error = 0x05
        case stderr = 0x06, stdinEOF = 0x07, signal = 0x08, window = 0x09, open2 = 0x0A, opened = 0x0B
    }

    public static let maxPayload = 4 * 1024 * 1024

    public var kind: Kind
    public var payload: Data

    public init(_ kind: Kind, _ payload: Data) { self.kind = kind; self.payload = payload }

    public static func open(cols: Int, rows: Int, cwd: String?, cmd: [String]) -> PTYFrame {
        var obj: [String: Any] = ["cols": cols, "rows": rows, "cmd": cmd]
        obj["cwd"] = cwd ?? NSNull()
        return PTYFrame(.open, (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data())
    }

    public static func resize(cols: Int, rows: Int) -> PTYFrame {
        PTYFrame(.resize, Data("{\"cols\":\(cols),\"rows\":\(rows)}".utf8))
    }

    public static func data(_ bytes: Data) -> PTYFrame { PTYFrame(.data, bytes) }

    public func encoded() -> Data {
        var out = Data(capacity: 5 + payload.count)
        out.append(kind.rawValue)
        var len = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }

    /// `{"code":N}` of an EXIT frame.
    public var exitCode: Int? {
        guard kind == .exit, let o = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { return nil }
        guard let n = o["code"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              !["d", "f"].contains(String(cString: n.objCType)) else { return nil }
        return n as? Int
    }

    /// `{"message":"..."}` of an ERROR frame.
    public var errorMessage: String? {
        guard kind == .error else { return nil }
        let o = try? JSONSerialization.jsonObject(with: payload) as? [String: Any]
        return (o?["message"] as? String) ?? String(data: payload, encoding: .utf8)
    }
}

public enum FrameError: Error, Equatable {
    case unknownType(UInt8), oversized(Int), invalidPayload
}

/// Incremental decoder for a byte stream of frames.
public struct PTYFrameDecoder: Sendable {
    private var buffer = Data()
    public init() {}

    public mutating func feed(_ bytes: Data) throws -> [PTYFrame] {
        append(bytes)
        var frames: [PTYFrame] = []
        while let frame = try nextFrame() { frames.append(frame) }
        return frames
    }

    public mutating func append(_ bytes: Data) { buffer.append(bytes) }

    public mutating func nextFrame(maxPayload: Int = PTYFrame.maxPayload) throws -> PTYFrame? {
        guard buffer.count >= 5 else { return nil }
        let base = buffer.startIndex
        let type = buffer[base]
        guard let kind = PTYFrame.Kind(rawValue: type) else { throw FrameError.unknownType(type) }
        let len = Int(buffer[base + 1]) << 24 | Int(buffer[base + 2]) << 16 | Int(buffer[base + 3]) << 8 | Int(buffer[base + 4])
        guard len <= maxPayload else { throw FrameError.oversized(len) }
        guard buffer.count >= 5 + len else { return nil }
        let frame = PTYFrame(kind, Data(buffer[(base + 5)..<(base + 5 + len)]))
        buffer = Data(buffer[(base + 5 + len)...])
        return frame
    }

    public mutating func takeBufferedBytes() -> Data {
        defer { buffer = Data() }
        return buffer
    }
}
