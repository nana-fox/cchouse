import Foundation
import libzstd

/// Streaming zstd decoder (multi-frame; long windows up to 2 GiB as `zstd --long=31` writes).
final class ZstdStream {
    struct Failure: Error, CustomStringConvertible {
        let description: String

        init(_ description: String) { self.description = description }
    }

    private let ctx: OpaquePointer
    private var out: [UInt8]
    /// The last decode call ended exactly at a frame boundary (a truncated archive never does).
    private(set) var atFrameEnd = true

    init() throws {
        guard let c = ZSTD_createDCtx() else { throw Failure("无法初始化 zstd 解压") }
        ctx = c
        _ = ZSTD_DCtx_setParameter(ctx, ZSTD_d_windowLogMax, 31)
        out = [UInt8](repeating: 0, count: ZSTD_DStreamOutSize())
    }

    deinit { ZSTD_freeDCtx(ctx) }

    /// Decodes `data`, handing each output block to `sink`; stops early (returns false) once `sink` returns false.
    @discardableResult
    func feed(_ data: Data, sink: (Data) -> Bool) throws -> Bool {
        try data.withUnsafeBytes { raw -> Bool in
            var input = ZSTD_inBuffer(src: raw.baseAddress, size: raw.count, pos: 0)
            var full = false
            repeat {
                let (r, produced) = out.withUnsafeMutableBytes { o -> (Int, Int) in
                    var output = ZSTD_outBuffer(dst: o.baseAddress, size: o.count, pos: 0)
                    let r = ZSTD_decompressStream(ctx, &output, &input)
                    return (r, output.pos)
                }
                if ZSTD_isError(r) != 0 {
                    throw Failure("运行环境压缩数据损坏（\(String(cString: ZSTD_getErrorName(r)))）")
                }
                atFrameEnd = r == 0
                if produced > 0, !sink(Data(out[0..<produced])) { return false }
                full = produced == out.count
            } while input.pos < input.size || full
            return true
        }
    }
}
