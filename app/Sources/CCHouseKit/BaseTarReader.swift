import Darwin
import Foundation

/// Streaming reader for a base release tar (ustar / pax, GNU sparse 1.0 and 0.1 as bsdtar and GNU tar write
/// them) that writes only the three base files, holes kept as holes.
///
/// Only `<name>` or `<folder>/<name>` for the three base file names is ever created, inside `dir`, with
/// O_EXCL | O_NOFOLLOW and mode 0600: owners, modes, links, devices and every other member never reach the
/// disk. `..` / absolute paths and a link or device under a base file name are refused. Logical sizes
/// (what a sparse member expands to) count against `maxLogicalBytes`.
final class BaseTarReader {
    typealias Failure = BaseInstaller.Failure

    private enum State {
        case header
        case paxBody(remaining: Int, global: Bool)
        case sparseMap
        case fileData
        case skipData
        case pad(Int)
        case end
    }

    private struct Extent { let offset: Int64; let length: Int64 }

    static let paxLimit = 1 << 20
    static let sparseMapLimit = 16 << 20

    private let dir: URL
    private let names: Set<String>
    private let maxLogicalBytes: Int64
    private var logicalBytes: Int64 = 0
    private var state = State.header
    private var buf = Data()
    private var pax: [String: String] = [:]

    // The member being read.
    private var memberRemaining: Int64 = 0
    private var memberPad = 0
    private var memberPath = ""
    private var realSize: Int64 = 0
    private var extents: [Extent] = []
    private var extentIndex = 0
    private var extentLeft: Int64 = 0
    private var writer: SparseFileWriter?
    private var mapCount: Int?
    private var mapNewlines = 0

    init(into dir: URL, names: Set<String>, maxLogicalBytes: Int64) {
        self.dir = dir
        self.names = names
        self.maxLogicalBytes = maxLogicalBytes
    }

    deinit { writer?.close() }

    /// Consumes the next bytes of the (decompressed) tar stream.
    func feed(_ data: Data) throws {
        var i = data.startIndex
        while i < data.endIndex {
            let available = data.endIndex - i
            switch state {
            case .end:
                return // trailing record padding
            case .header:
                let n = min(512 - buf.count, available)
                buf.append(data[i ..< i + n]); i += n
                if buf.count == 512 { let h = buf; buf.removeAll(keepingCapacity: true); try header(h) }
            case .paxBody(let remaining, let global):
                let n = min(remaining, available)
                buf.append(data[i ..< i + n]); i += n
                if n == remaining {
                    let body = buf; buf.removeAll(keepingCapacity: true)
                    let records = try Self.paxRecords(body)
                    if !global { pax.merge(records) { _, new in new } }
                    state = memberPad > 0 ? .pad(memberPad) : .header
                } else {
                    state = .paxBody(remaining: remaining - n, global: global)
                }
            case .sparseMap:
                let n = min(512 - buf.count % 512, available)
                buf.append(data[i ..< i + n]); i += n
                memberRemaining -= Int64(n)
                if buf.count % 512 == 0 { try sparseMapBlock() }
            case .fileData:
                let n = Int(min(Int64(available), memberRemaining))
                try data[i ..< i + n].withUnsafeBytes { try write($0) }
                i += n
                memberRemaining -= Int64(n)
                if memberRemaining == 0 { try finishFile() }
            case .skipData:
                let n = Int(min(Int64(available), memberRemaining))
                i += n
                memberRemaining -= Int64(n)
                if memberRemaining == 0 { state = memberPad > 0 ? .pad(memberPad) : .header }
            case .pad(let left):
                let n = min(left, available)
                i += n
                state = n == left ? .header : .pad(left - n)
            }
        }
    }

    /// The stream ended: it must have stopped between members (an end-of-archive block is optional).
    func finish() throws {
        switch state {
        case .end: return
        case .header where buf.isEmpty: return
        default: throw Failure("运行环境压缩包不完整（下载是否中断？），请重新获取")
        }
    }

    // MARK: headers

    private func header(_ h: Data) throws {
        if h.allSatisfy({ $0 == 0 }) { state = .end; return }
        let b = [UInt8](h)
        guard b[257 ..< 262].elementsEqual("ustar".utf8) else { throw Self.corrupt }
        // Unsigned sum as POSIX says; some old writers summed signed bytes.
        let unsigned = b.indices.reduce(0) { $0 + Int((148 ..< 156).contains($1) ? 0x20 : b[$1]) }
        let signed = b.indices.reduce(0) { $0 + ((148 ..< 156).contains($1) ? 0x20 : Int(Int8(bitPattern: b[$1]))) }
        guard let sum = Self.number(b[148 ..< 156]), sum == Int64(unsigned) || sum == Int64(signed) else { throw Self.corrupt }
        guard let headerSize = Self.number(b[124 ..< 136]) else { throw Self.corrupt }
        let type = b[156]
        let size = try pax["size"].map { v -> Int64 in guard let n = Int64(v), n >= 0 else { throw Self.corrupt }; return n } ?? headerSize
        let pad = Int((512 - size % 512) % 512)

        switch type {
        case UInt8(ascii: "x"), UInt8(ascii: "g"):
            guard headerSize <= Self.paxLimit else { throw Failure("运行环境压缩包格式异常（扩展头过大）") }
            memberPad = Int((512 - headerSize % 512) % 512)
            state = headerSize == 0 ? (memberPad > 0 ? .pad(memberPad) : .header)
                                    : .paxBody(remaining: Int(headerSize), global: type == UInt8(ascii: "g"))
            return
        case UInt8(ascii: "L"), UInt8(ascii: "K"), UInt8(ascii: "S"), UInt8(ascii: "N"), UInt8(ascii: "M"):
            throw Failure("运行环境压缩包使用了不支持的 tar 格式，请使用官方 .tar.zst")
        default:
            break
        }

        let attrs = pax
        pax = [:]
        var name = Self.string(b[0 ..< 100])
        if b[257 ..< 263].elementsEqual("ustar\0".utf8) {
            let prefix = Self.string(b[345 ..< 500])
            if !prefix.isEmpty { name = prefix + "/" + name }
        }
        name = attrs["GNU.sparse.name"] ?? attrs["path"] ?? name
        let target = try Self.target(name, names: names)
        let regular = type == 0 || type == UInt8(ascii: "0") || type == UInt8(ascii: "7")

        memberRemaining = size
        memberPad = pad
        guard let target, regular else {
            if target != nil, type != UInt8(ascii: "5") {
                throw Failure("运行环境压缩包中的 \(name) 不是普通文件，已拒绝")
            }
            state = size > 0 ? .skipData : (pad > 0 ? .pad(pad) : .header)
            return
        }

        memberPath = target
        extents = []
        extentIndex = 0
        extentLeft = 0
        let sparse = attrs["GNU.sparse.major"] != nil || attrs["GNU.sparse.map"] != nil || attrs["GNU.sparse.offset"] != nil
        if !sparse {
            realSize = size
            try countLogical(size)
            try startExtents([Extent(offset: 0, length: size)])
        } else if attrs["GNU.sparse.major"] == "1", attrs["GNU.sparse.minor"] == "0" {
            guard let real = attrs["GNU.sparse.realsize"].flatMap(Int64.init), real >= 0 else { throw Self.corrupt }
            realSize = real
            try countLogical(real)
            mapCount = nil
            mapNewlines = 0
            state = .sparseMap
        } else if let map = attrs["GNU.sparse.map"], attrs["GNU.sparse.offset"] == nil {
            // GNU sparse 0.1: the map is in the pax header, the data holds the extents back to back.
            guard let real = (attrs["GNU.sparse.size"] ?? attrs["GNU.sparse.realsize"]).flatMap(Int64.init), real >= 0 else { throw Self.corrupt }
            let numbers = try map.split(separator: ",", omittingEmptySubsequences: false).map { s -> Int64 in
                guard let n = Int64(s), n >= 0 else { throw Self.corrupt }
                return n
            }
            guard numbers.count % 2 == 0 else { throw Self.corrupt }
            realSize = real
            try countLogical(real)
            try startExtents(stride(from: 0, to: numbers.count, by: 2).map { Extent(offset: numbers[$0], length: numbers[$0 + 1]) })
        } else {
            throw Failure("运行环境压缩包使用了不支持的稀疏格式，请使用官方 .tar.zst")
        }
    }

    /// GNU sparse 1.0: decimal "count\n" then "offset\nlength\n" pairs, padded to 512 bytes, before the data.
    /// Called per 512-byte block; the map is parsed once all 1 + 2 * count numbers are in.
    private func sparseMapBlock() throws {
        guard buf.count <= Self.sparseMapLimit, memberRemaining >= 0 else { throw Failure("运行环境压缩包格式异常（稀疏表过大）") }
        mapNewlines += buf.suffix(512).reduce(0) { $0 + ($1 == UInt8(ascii: "\n") ? 1 : 0) }
        if mapCount == nil, mapNewlines >= 1 {
            let first = buf.prefix { $0 != UInt8(ascii: "\n") }
            guard let count = Int(String(decoding: first, as: UTF8.self)), count >= 0, count <= Self.sparseMapLimit / 4 else { throw Self.corrupt }
            mapCount = count
        }
        guard let count = mapCount, mapNewlines >= 1 + 2 * count else {
            if memberRemaining == 0 { throw Self.corrupt }
            return
        }
        let lines = buf.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        var list: [Extent] = []
        list.reserveCapacity(count)
        for k in 0 ..< count {
            guard let off = Int64(String(decoding: lines[1 + 2 * k], as: UTF8.self)),
                  let len = Int64(String(decoding: lines[2 + 2 * k], as: UTF8.self)) else { throw Self.corrupt }
            list.append(Extent(offset: off, length: len))
        }
        buf.removeAll(keepingCapacity: false)
        try startExtents(list)
    }

    /// Validates the extents against the logical size and the member's remaining data, then streams them.
    private func startExtents(_ list: [Extent]) throws {
        var end: Int64 = 0, total: Int64 = 0
        for e in list {
            guard e.offset >= end, e.length >= 0, e.offset <= realSize, e.length <= realSize - e.offset else { throw Self.corrupt }
            end = e.offset + e.length
            total += e.length
        }
        guard total == memberRemaining else { throw Self.corrupt }
        extents = list
        try openFile()
        state = .fileData
        if memberRemaining == 0 { try finishFile() }
    }

    private func countLogical(_ n: Int64) throws {
        logicalBytes += n
        if logicalBytes > maxLogicalBytes {
            throw Failure("运行环境解压后超过 \(maxLogicalBytes >> 30) GB 上限，已中止（压缩包异常或不是 cchouse 运行环境）")
        }
    }

    // MARK: files

    private func openFile() throws {
        let url = dir.appendingPathComponent(memberPath)
        let parent = url.deletingLastPathComponent()
        if parent.path != dir.path {
            var st = stat()
            if lstat(parent.path, &st) != 0 {
                guard mkdir(parent.path, 0o700) == 0 else { throw Failure("解压运行环境失败：\(String(cString: strerror(errno)))") }
            } else if (st.st_mode & S_IFMT) != S_IFDIR {
                throw Self.corrupt
            }
        }
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            if errno == EEXIST { throw Failure("运行环境压缩包中 \(memberPath) 出现了不止一次，已拒绝") }
            throw Failure("解压运行环境失败：\(String(cString: strerror(errno)))")
        }
        do { writer = try SparseFileWriter(fd: fd, size: realSize) } catch { Darwin.close(fd); throw error }
    }

    /// Member data → the extents in order; the gaps between them are holes.
    private func write(_ raw: UnsafeRawBufferPointer) throws {
        guard let writer else { return }
        var p = raw.baseAddress!, left = raw.count
        while left > 0 {
            if extentLeft == 0 {
                guard extentIndex < extents.count else { throw Self.corrupt }
                let e = extents[extentIndex]
                extentIndex += 1
                try writer.skip(to: e.offset)
                extentLeft = e.length
                continue
            }
            let n = Int(min(Int64(left), extentLeft))
            try writer.write(UnsafeRawBufferPointer(start: p, count: n))
            p += n; left -= n
            extentLeft -= Int64(n)
        }
    }

    private func finishFile() throws {
        guard let w = writer else { return }
        writer = nil
        defer { w.close() }
        try w.finish()
        state = memberPad > 0 ? .pad(memberPad) : .header
    }

    // MARK: parsing

    private static let corrupt = Failure("运行环境压缩包损坏或格式异常，请重新获取")

    /// The path inside `dir` for a base file member (`name` or `folder/name`), nil for any other member.
    static func target(_ raw: String, names: Set<String>) throws -> String? {
        guard !raw.hasPrefix("/") else { throw Failure("运行环境压缩包含有不安全的路径，已拒绝") }
        var parts = raw.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        while parts.first == "." { parts.removeFirst() }
        guard !parts.contains("..") else { throw Failure("运行环境压缩包含有不安全的路径，已拒绝") }
        parts.removeAll { $0 == "." }
        guard let last = parts.last, names.contains(last) else { return nil }
        switch parts.count {
        case 1: return last
        case 2 where !parts[0].hasPrefix("."): return parts[0] + "/" + last
        default: return nil
        }
    }

    /// Octal (NUL / space padded) or base-256 (high bit set) header number.
    static func number(_ field: ArraySlice<UInt8>) -> Int64? {
        guard let first = field.first else { return nil }
        if first & 0x80 != 0 {
            var v: Int64 = Int64(first & 0x7F)
            for byte in field.dropFirst() {
                guard v <= (Int64.max >> 8) else { return nil }
                v = v << 8 | Int64(byte)
            }
            return v
        }
        var v: Int64 = 0, seen = false
        for byte in field {
            switch byte {
            case UInt8(ascii: "0") ... UInt8(ascii: "7"):
                guard v <= (Int64.max >> 3) else { return nil }
                v = v << 3 | Int64(byte - UInt8(ascii: "0")); seen = true
            case 0, UInt8(ascii: " "):
                if seen { return v }
            default:
                return nil
            }
        }
        return seen ? v : 0
    }

    private static func string(_ field: ArraySlice<UInt8>) -> String {
        String(decoding: field.prefix { $0 != 0 }, as: UTF8.self)
    }

    /// "<len> <key>=<value>\n" records.
    static func paxRecords(_ body: Data) throws -> [String: String] {
        var out: [String: String] = [:]
        let b = [UInt8](body)
        var i = 0
        while i < b.count {
            if b[i] == 0 { break } // NUL padding
            guard let space = b[i...].firstIndex(of: UInt8(ascii: " ")),
                  let len = Int(String(decoding: b[i ..< space], as: UTF8.self)), len > space - i + 1, i + len <= b.count,
                  b[i + len - 1] == UInt8(ascii: "\n") else { throw corrupt }
            let record = b[(space + 1) ..< (i + len - 1)]
            guard let eq = record.firstIndex(of: UInt8(ascii: "=")) else { throw corrupt }
            out[String(decoding: record[record.startIndex ..< eq], as: UTF8.self)] = String(decoding: record[(eq + 1)...], as: UTF8.self)
            i += len
        }
        return out
    }
}

/// Writes a file front to back, keeping every all-zero filesystem block a hole.
///
/// Skipping zeros is not enough on APFS: gaps it is handed by lseek / ftruncate get zero-filled at writeback
/// (measured: every gap ≤ 16 MiB ended up allocated), which turned the ~2 GiB of data in the 12 GiB official
/// raw into ~9 GiB on disk (issue #1). Each zero run is therefore punched out (F_PUNCHHOLE) as soon as it
/// ends, so peak allocation stays at the real data. Where punching is not supported the file is still
/// correct, only not sparse.
final class SparseFileWriter {
    private let fd: Int32
    private let size: Int64
    private let blockSize: Int
    private let zero: [UInt8]
    /// Next logical offset.
    private(set) var position: Int64 = 0
    /// The block being assembled (starts at `position - fill`).
    private var block: [UInt8]
    private var fill = 0
    /// Contiguous non-zero blocks waiting for one pwrite.
    private var run: [UInt8] = []
    private var runStart: Int64 = 0
    /// Start of the current zero run (block aligned).
    private var holeStart: Int64?
    private var canPunch = true
    private var closed = false
    private static let runLimit = 1 << 20

    init(fd: Int32, size: Int64) throws {
        self.fd = fd
        self.size = size
        var fs = statfs()
        let bs = fstatfs(fd, &fs) == 0 ? Int(fs.f_bsize) : 4096
        blockSize = (512 ... (1 << 20)).contains(bs) && bs & (bs - 1) == 0 ? bs : 4096
        zero = [UInt8](repeating: 0, count: blockSize)
        block = zero
        guard ftruncate(fd, off_t(size)) == 0 else { throw BaseInstaller.Failure("解压运行环境失败：\(String(cString: strerror(errno)))") }
    }

    deinit { close() }

    func close() {
        if !closed { closed = true; Darwin.close(fd) }
    }

    func write(_ data: UnsafeRawBufferPointer) throws {
        guard Int64(data.count) <= size - position else { throw BaseInstaller.Failure("运行环境压缩包损坏或格式异常，请重新获取") }
        var p = data.baseAddress!, left = data.count
        while left > 0 {
            if fill == 0, left >= blockSize {
                try completeBlock(UnsafeRawBufferPointer(start: p, count: blockSize), at: position)
                position += Int64(blockSize); p += blockSize; left -= blockSize
                continue
            }
            let n = min(blockSize - fill, left)
            block.withUnsafeMutableBytes { _ = memcpy($0.baseAddress! + fill, p, n) }
            fill += n; position += Int64(n); p += n; left -= n
            if fill == blockSize { try completeAssembled() }
        }
    }

    /// Zeros up to `offset` (a hole).
    func skip(to offset: Int64) throws {
        guard offset >= position, offset <= size else { throw BaseInstaller.Failure("运行环境压缩包损坏或格式异常，请重新获取") }
        var left = offset - position
        if fill > 0, left > 0 {
            let n = Int(min(Int64(blockSize - fill), left))
            block.withUnsafeMutableBytes { _ = memset($0.baseAddress! + fill, 0, n) }
            fill += n; position += Int64(n); left -= Int64(n)
            if fill == blockSize { try completeAssembled() }
        }
        if left >= Int64(blockSize) {
            let whole = left / Int64(blockSize) * Int64(blockSize)
            try beginHole(at: position)
            position += whole; left -= whole
        }
        if left > 0 {
            block.withUnsafeMutableBytes { _ = memset($0.baseAddress!, 0, Int(left)) }
            fill = Int(left); position += left
        }
    }

    /// Everything up to `size` written: the tail is a hole, pending data goes out, trailing zeros are punched.
    func finish() throws {
        try skip(to: size)
        if fill > 0 {
            let start = position - Int64(fill)
            let isZero = block.withUnsafeBytes { memcmp($0.baseAddress!, zero, fill) == 0 }
            if !isZero {
                try endHole(at: start)
                if run.isEmpty { runStart = start }
                run.append(contentsOf: block[0 ..< fill])
            }
            fill = 0
        }
        try flushRun()
        if let h = holeStart {
            let end = size / Int64(blockSize) * Int64(blockSize)
            if end > h { punch(h, end - h) }
            holeStart = nil
        }
    }

    private func completeAssembled() throws {
        let start = position - Int64(blockSize)
        fill = 0
        try block.withUnsafeBytes { try completeBlock($0, at: start) }
    }

    private func completeBlock(_ b: UnsafeRawBufferPointer, at offset: Int64) throws {
        if memcmp(b.baseAddress!, zero, blockSize) == 0 {
            try beginHole(at: offset)
        } else {
            try endHole(at: offset)
            if run.isEmpty { runStart = offset }
            run.append(contentsOf: b)
            if run.count >= Self.runLimit { try flushRun() }
        }
    }

    private func beginHole(at offset: Int64) throws {
        try flushRun()
        if holeStart == nil { holeStart = offset }
    }

    private func endHole(at offset: Int64) throws {
        if let h = holeStart {
            if offset > h { punch(h, offset - h) }
            holeStart = nil
        }
    }

    private func flushRun() throws {
        guard !run.isEmpty else { return }
        var done = 0
        try run.withUnsafeBytes { raw in
            while done < raw.count {
                let n = pwrite(fd, raw.baseAddress! + done, raw.count - done, off_t(runStart) + off_t(done))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw BaseInstaller.Failure("写入运行环境失败：\(String(cString: strerror(errno)))")
                }
                done += n
            }
        }
        run.removeAll(keepingCapacity: true)
    }

    private func punch(_ offset: Int64, _ length: Int64) {
        guard canPunch, length > 0 else { return }
        var hole = fpunchhole_t(fp_flags: 0, reserved: 0, fp_offset: off_t(offset), fp_length: off_t(length))
        if fcntl(fd, F_PUNCHHOLE, &hole) != 0 { canPunch = false }
    }
}
