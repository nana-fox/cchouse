import CCHCore
import Foundation
import zlib

/// Only gzip and the POSIX ustar/pax subset defined by the plugin format are interpreted.
enum PluginTar {
    static let maxExpandedBytes = 256 * 1024 * 1024
    static let maxEntries = 1024
    static let chunkSize = 64 * 1024

    struct Member {
        let path: String
        let mode: mode_t
        let offset: UInt64
        let size: Int
        let isDirectory: Bool
    }

    /// The caller has verified and rewound this compressed file. Read only through its open handle.
    static func inflateArchive(_ compressed: FileHandle, size: Int, to output: FileHandle) throws {
        var stream = z_stream()
        guard inflateInit2_(&stream, 16 + MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK
        else { throw PluginStoreError.pluginInvalid }
        defer { inflateEnd(&stream) }

        var remaining = size
        var expanded = 0
        var ended = false
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        while remaining > 0 {
            let count = min(remaining, chunkSize)
            var input = try PluginFiles.readExactly(compressed, count: count)
            remaining -= count
            try input.withUnsafeMutableBytes { raw in
                stream.next_in = raw.bindMemory(to: UInt8.self).baseAddress
                stream.avail_in = UInt32(count)
                repeat {
                    if ended {
                        guard stream.avail_in > 0 else { break }
                        guard inflateReset(&stream) == Z_OK else { throw PluginStoreError.pluginInvalid }
                        ended = false
                    }
                    let status = buffer.withUnsafeMutableBufferPointer { destination in
                        stream.next_out = destination.baseAddress
                        stream.avail_out = UInt32(destination.count)
                        return inflate(&stream, Z_NO_FLUSH)
                    }
                    let written = chunkSize - Int(stream.avail_out)
                    guard status == Z_OK || status == Z_STREAM_END ||
                            (status == Z_BUF_ERROR && stream.avail_in == 0 && written == 0),
                          written <= maxExpandedBytes - expanded else { throw PluginStoreError.pluginInvalid }
                    expanded += written
                    if written > 0 { try output.write(contentsOf: Data(buffer.prefix(written))) }
                    ended = status == Z_STREAM_END
                } while stream.avail_in > 0 || stream.avail_out == 0
            }
        }
        guard ended, expanded.isMultiple(of: 512) else { throw PluginStoreError.pluginInvalid }
        try output.seek(toOffset: 0)
    }

    static func members(in file: FileHandle) throws -> [Member] {
        let end = try file.seekToEnd()
        try file.seek(toOffset: 0)
        var members: [Member] = []
        var override: Pax?
        while true {
            let block = try PluginFiles.readExactly(file, count: 512)
            if block.allSatisfy({ $0 == 0 }) {
                guard override == nil, try PluginFiles.readExactly(file, count: 512).allSatisfy({ $0 == 0 })
                else { throw PluginStoreError.pluginInvalid }
                while let padding = try file.read(upToCount: chunkSize), !padding.isEmpty {
                    guard padding.allSatisfy({ $0 == 0 }) else { throw PluginStoreError.pluginInvalid }
                }
                return members
            }

            let header = try Header(block)
            let offset = try file.offset()
            if header.kind == 120 { // pax extended header for the next member
                guard override == nil, members.count < maxEntries, (1...16 * 1024).contains(header.size) else {
                    throw PluginStoreError.pluginInvalid
                }
                override = try Pax(PluginFiles.readExactly(file, count: header.size))
                try advance(file, offset: offset, size: header.size, end: end)
                continue
            }

            let size = override?.size ?? header.size
            let isDirectory = header.kind == 53
            let pathBytes = try override?.path ?? header.rawPath()
            guard var path = String(data: pathBytes, encoding: .utf8), members.count < maxEntries,
                  isDirectory ? size == 0 && header.mode == 0o755 : [0o644, 0o755].contains(header.mode)
            else { throw PluginStoreError.pluginInvalid }
            // POSIX tar writers may mark directory entries with one terminal slash.
            if isDirectory && path.utf8.last == 47 {
                path = String(decoding: path.utf8.dropLast(), as: UTF8.self)
            }
            guard PluginRules.pathComponents(path) != nil else { throw PluginStoreError.pluginInvalid }
            members.append(Member(path: path, mode: header.mode, offset: offset, size: size, isDirectory: isDirectory))
            override = nil
            try advance(file, offset: offset, size: size, end: end)
        }
    }

    private static func advance(_ file: FileHandle, offset: UInt64, size: Int, end: UInt64) throws {
        guard size <= maxExpandedBytes else { throw PluginStoreError.pluginInvalid }
        let padded = UInt64((size + 511) / 512 * 512)
        guard offset + padded <= end else { throw PluginStoreError.pluginInvalid }
        try file.seek(toOffset: offset + padded)
    }

    private struct Header {
        let block: Data
        let kind: UInt8
        let mode: mode_t
        let size: Int

        init(_ block: Data) throws {
            let checksum = block[..<148].reduce(0) { $0 + Int($1) } + 8 * 32
                + block[156...].reduce(0) { $0 + Int($1) }
            guard block[257..<265].elementsEqual([117, 115, 116, 97, 114, 0, 48, 48]),
                  try Self.octal(block[148..<156]) == checksum,
                  [UInt8(0), 48, 53, 120].contains(block[156]),
                  block[157..<257].allSatisfy({ $0 == 0 }),
                  block[500..<512].allSatisfy({ $0 == 0 }) else { throw PluginStoreError.pluginInvalid }
            self.block = block
            kind = block[156]
            let rawMode = try Self.octal(block[100..<108])
            guard rawMode <= 0o7777, rawMode & 0o7022 == 0 else { throw PluginStoreError.pluginInvalid }
            mode = mode_t(rawMode)
            size = try Self.octal(block[124..<136])
        }

        func rawPath() throws -> Data {
            let name = try Self.field(block[0..<100])
            let prefix = try Self.field(block[345..<500])
            guard !name.isEmpty else { throw PluginStoreError.pluginInvalid }
            return prefix.isEmpty ? name : prefix + Data([47]) + name
        }

        private static func field(_ slice: Data) throws -> Data {
            let bytes = slice.prefix { $0 != 0 }
            guard slice.dropFirst(bytes.count).allSatisfy({ $0 == 0 }) else { throw PluginStoreError.pluginInvalid }
            return Data(bytes)
        }

        private static func octal(_ slice: Data) throws -> Int {
            let field = slice.drop(while: { $0 == 32 })
            let digits = field.prefix { (48...55).contains($0) }
            guard !digits.isEmpty, field.dropFirst(digits.count).allSatisfy({ $0 == 0 || $0 == 32 }),
                  let value = Int(String(decoding: digits, as: UTF8.self), radix: 8)
            else { throw PluginStoreError.pluginInvalid }
            return value
        }
    }

    private struct Pax {
        let path: Data?
        let size: Int?

        init(_ data: Data) throws {
            let allowed = Set(["path", "size", "mtime", "atime", "ctime", "uid", "gid", "uname", "gname"])
            var fields: [String: Data] = [:]
            var offset = 0
            while offset < data.count {
                let digits = data[offset...].prefix { (48...57).contains($0) }
                let space = offset + digits.count
                guard !digits.isEmpty, digits.first != 48, space < data.count, data[space] == 32,
                      let length = Int(String(decoding: digits, as: UTF8.self)), length <= data.count - offset,
                      length > digits.count + 3, data[offset + length - 1] == 10
                else { throw PluginStoreError.pluginInvalid }

                let record = data[(space + 1)..<(offset + length - 1)]
                guard let separator = record.firstIndex(of: 61),
                      let key = String(data: record[..<separator], encoding: .utf8),
                      allowed.contains(key), fields[key] == nil
                else { throw PluginStoreError.pluginInvalid }
                let value = Data(record[(separator + 1)...])
                guard !value.contains(0), String(data: value, encoding: .utf8) != nil
                else { throw PluginStoreError.pluginInvalid }
                fields[key] = value
                offset += length
            }

            path = fields["path"]
            if let value = fields["size"] {
                guard !value.isEmpty, value.allSatisfy({ (48...57).contains($0) }),
                      let parsed = Int(String(decoding: value, as: UTF8.self)), parsed <= maxExpandedBytes
                else { throw PluginStoreError.pluginInvalid }
                size = parsed
            } else {
                size = nil
            }
        }
    }
}
