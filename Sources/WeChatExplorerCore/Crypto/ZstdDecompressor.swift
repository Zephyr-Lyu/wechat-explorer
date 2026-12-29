import Foundation
import libzstd

public enum ZstdError: LocalizedError, Sendable {
    case decompressionFailed(String)
    case payloadTooLarge

    public var errorDescription: String? {
        switch self {
        case .decompressionFailed(let msg):
            return "Zstd 解压失败：\(msg)"
        case .payloadTooLarge:
            return "Zstd 解压结果超出安全上限"
        }
    }
}

public enum ZstdDecompressor {
    public static let frameMagic: [UInt8] = [0x28, 0xB5, 0x2F, 0xFD]
    private static let maxOutputSize = 64 * 1024 * 1024 // 64 MB safety cap

    public static func isZstdCompressed(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        return data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            return bytes[0] == frameMagic[0]
                && bytes[1] == frameMagic[1]
                && bytes[2] == frameMagic[2]
                && bytes[3] == frameMagic[3]
        }
    }

    public static func compress(_ data: Data, level: Int32 = 3) throws -> Data {
        let bound = ZSTD_compressBound(data.count)
        var out = Data(count: bound)
        let written: Int = data.withUnsafeBytes { srcRaw in
            out.withUnsafeMutableBytes { dstRaw in
                ZSTD_compress(dstRaw.baseAddress, bound, srcRaw.baseAddress, data.count, level)
            }
        }
        guard ZSTD_isError(written) == 0 else {
            let msg = String(cString: ZSTD_getErrorName(written))
            throw ZstdError.decompressionFailed(msg)
        }
        out.count = written
        return out
    }

    public static func decompress(_ data: Data) throws -> Data {
        guard !data.isEmpty else { return Data() }

        let contentSize = data.withUnsafeBytes { raw -> UInt64 in
            ZSTD_getFrameContentSize(raw.baseAddress, data.count)
        }

        // Known size fast path (avoid ZSTD_CONTENTSIZE_UNKNOWN = UInt64.max and ERROR = UInt64.max - 1)
        let unknownSize = UInt64.max
        let errorSize = UInt64.max - 1
        if contentSize != unknownSize && contentSize != errorSize {
            guard contentSize <= UInt64(maxOutputSize) else {
                throw ZstdError.payloadTooLarge
            }
            if contentSize == 0 {
                return Data()
            }
            var out = Data(count: Int(contentSize))
            let written: Int = data.withUnsafeBytes { srcRaw in
                out.withUnsafeMutableBytes { dstRaw in
                    ZSTD_decompress(dstRaw.baseAddress, Int(contentSize), srcRaw.baseAddress, data.count)
                }
            }
            guard ZSTD_isError(written) == 0 else {
                let msg = String(cString: ZSTD_getErrorName(written))
                throw ZstdError.decompressionFailed(msg)
            }
            out.count = written
            return out
        }

        // Streaming fallback when frame header omits content size
        guard let dstream = ZSTD_createDStream() else {
            throw ZstdError.decompressionFailed("无法创建 ZSTD_DStream")
        }
        defer { ZSTD_freeDStream(dstream) }

        let initResult = ZSTD_initDStream(dstream)
        guard ZSTD_isError(initResult) == 0 else {
            throw ZstdError.decompressionFailed(String(cString: ZSTD_getErrorName(initResult)))
        }

        var output = Data()
        let chunkSize = max(ZSTD_DStreamOutSize(), 16 * 1024)
        var chunk = [UInt8](repeating: 0, count: chunkSize)

        try data.withUnsafeBytes { srcRaw in
            guard let srcBase = srcRaw.baseAddress else { return }
            var inBuf = ZSTD_inBuffer(src: srcBase, size: data.count, pos: 0)
            while inBuf.pos < inBuf.size {
                let result: Int = chunk.withUnsafeMutableBufferPointer { dstPtr in
                    var outBuf = ZSTD_outBuffer(dst: dstPtr.baseAddress, size: dstPtr.count, pos: 0)
                    let ret = ZSTD_decompressStream(dstream, &outBuf, &inBuf)
                    if ZSTD_isError(ret) == 0 && outBuf.pos > 0 {
                        output.append(dstPtr.baseAddress!, count: outBuf.pos)
                    }
                    return ret
                }
                guard ZSTD_isError(result) == 0 else {
                    throw ZstdError.decompressionFailed(String(cString: ZSTD_getErrorName(result)))
                }
                guard output.count <= maxOutputSize else {
                    throw ZstdError.payloadTooLarge
                }
            }
        }

        return output
    }
}
