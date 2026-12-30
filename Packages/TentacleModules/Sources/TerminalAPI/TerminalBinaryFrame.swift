import Foundation
import Compression

/// Binary WebSocket wire frame codec matching `Services/Host/binary_frame.go`.
///
/// Header layout (12 bytes):
/// `[version: UInt8 = 1][opcode: UInt8][flags: UInt8][reserved: UInt8][seq: UInt64 BE][payload...]`
///
/// Compression flag `0x01` uses standard RFC 1950 zlib (`0x78 ...` + raw DEFLATE + 4-byte Adler-32),
/// decoded/encoded via Apple's native `Compression` (`COMPRESSION_ZLIB` raw DEFLATE) with zero
/// third-party dependencies and a strict 4 MiB decompression ceiling.
public enum TerminalBinaryFrame {
    public static let version: UInt8 = 1
    public static let headerBytes = 12
    public static let flagZlib: UInt8 = 0x01
    public static let compressMinBytes = 1024
    public static let maxDecompressedBytes = 4 * 1024 * 1024

    public enum Opcode: UInt8, Sendable {
        case output = 1
        case snapshotChunk = 2
        case input = 3
        case protocolReply = 4
        case ack = 5
    }

    public struct SnapshotMeta: Decodable, Sendable {
        public let more: Bool
        public let generation: Int
        public let truncated: Bool?
        public let alternate: Bool?
        public let snapshotCols: Int?
        public let snapshotRows: Int?
    }

    public struct DecodedFrame: Sendable {
        public let opcode: Opcode
        public let sequence: UInt64
        public let payload: Data
    }

    public enum CodecError: Error, Sendable {
        case truncated
        case unsupportedVersion(UInt8)
        case unknownOpcode(UInt8)
        case decompressionFailed
        case payloadTooLarge
        case malformedSnapshotMeta
    }

    public static func encode(
        opcode: Opcode,
        sequence: UInt64,
        payload: Data,
        allowCompress: Bool = false
    ) -> Data {
        var flags: UInt8 = 0
        var body = payload
        if allowCompress, payload.count >= compressMinBytes,
           let compressed = zlibCompress(payload),
           compressed.count < (payload.count * 9) / 10 {
            body = compressed
            flags |= flagZlib
        }

        var frame = Data(capacity: headerBytes + body.count)
        frame.append(version)
        frame.append(opcode.rawValue)
        frame.append(flags)
        frame.append(0)
        var seqBE = sequence.bigEndian
        withUnsafeBytes(of: &seqBE) { frame.append(contentsOf: $0) }
        frame.append(body)
        return frame
    }

    public static func encodeInput(leaseEpoch: Int, data: Data) -> Data {
        var payload = Data(capacity: 8 + data.count)
        var epochBE = UInt64(max(0, leaseEpoch)).bigEndian
        withUnsafeBytes(of: &epochBE) { payload.append(contentsOf: $0) }
        payload.append(data)
        return encode(opcode: .input, sequence: 0, payload: payload, allowCompress: false)
    }

    public static func encodeProtocolReply(_ data: Data) -> Data {
        encode(opcode: .protocolReply, sequence: 0, payload: data, allowCompress: false)
    }

    public static func encodeAck(sequence: UInt64, bytes: Int) -> Data {
        var payload = Data(capacity: 4)
        var countBE = UInt32(clamping: max(0, bytes)).bigEndian
        withUnsafeBytes(of: &countBE) { payload.append(contentsOf: $0) }
        return encode(opcode: .ack, sequence: sequence, payload: payload, allowCompress: false)
    }

    public static func decode(_ raw: Data) throws -> DecodedFrame {
        guard raw.count >= headerBytes else { throw CodecError.truncated }
        let ver = raw[raw.startIndex]
        guard ver == version else { throw CodecError.unsupportedVersion(ver) }
        let opByte = raw[raw.startIndex + 1]
        guard let opcode = Opcode(rawValue: opByte) else { throw CodecError.unknownOpcode(opByte) }
        let flags = raw[raw.startIndex + 2]

        var seqBE: UInt64 = 0
        _ = withUnsafeMutableBytes(of: &seqBE) { dst in
            raw.copyBytes(to: dst, from: (raw.startIndex + 4)..<(raw.startIndex + 12))
        }
        let seq = UInt64(bigEndian: seqBE)
        let bodySlice = raw[(raw.startIndex + headerBytes)...]
        let payload: Data
        if (flags & flagZlib) != 0 {
            payload = try zlibDecompress(Data(bodySlice))
        } else {
            payload = Data(bodySlice)
        }
        return DecodedFrame(opcode: opcode, sequence: seq, payload: payload)
    }

    public static func decodeSnapshotChunk(_ payload: Data) throws -> (meta: SnapshotMeta, data: Data) {
        guard payload.count >= 4 else { throw CodecError.malformedSnapshotMeta }
        var metaLenBE: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &metaLenBE) { dst in
            payload.copyBytes(to: dst, from: payload.startIndex..<(payload.startIndex + 4))
        }
        let metaLen = Int(UInt32(bigEndian: metaLenBE))
        guard metaLen > 0, payload.count >= 4 + metaLen else { throw CodecError.malformedSnapshotMeta }
        let metaSlice = payload[(payload.startIndex + 4)..<(payload.startIndex + 4 + metaLen)]
        let meta = try JSONDecoder().decode(SnapshotMeta.self, from: Data(metaSlice))
        let chunkData = Data(payload[(payload.startIndex + 4 + metaLen)...])
        return (meta, chunkData)
    }

    // MARK: - RFC 1950 Zlib over Apple Compression (raw DEFLATE)

    public static func zlibCompress(_ input: Data) -> Data? {
        guard !input.isEmpty else { return nil }
        let dstCapacity = max(input.count + 64, 512)
        var rawDeflate = Data(count: dstCapacity)
        let written: Int = input.withUnsafeBytes { srcPtr in
            guard let srcBase = srcPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return rawDeflate.withUnsafeMutableBytes { dstPtr in
                guard let dstBase = dstPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(
                    dstBase, dstCapacity,
                    srcBase, input.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        guard written > 0 else { return nil }
        rawDeflate.count = written

        var out = Data(capacity: 2 + written + 4)
        // Standard RFC 1950 zlib header (DEFLATE, 32K window, fastest level, FCHECK valid: 0x7801 % 31 == 0)
        out.append(0x78)
        out.append(0x01)
        out.append(rawDeflate)
        var adlerBE = adler32(input).bigEndian
        withUnsafeBytes(of: &adlerBE) { out.append(contentsOf: $0) }
        return out
    }

    public static func zlibDecompress(_ input: Data) throws -> Data {
        // RFC 1950 header is at least 2 bytes (+4 bytes optional FDICT) + 4 byte Adler32 trailer.
        guard input.count >= 6 else { throw CodecError.decompressionFailed }
        let cmf = input[input.startIndex]
        let flg = input[input.startIndex + 1]
        guard (cmf & 0x0F) == 8, ((UInt16(cmf) << 8 | UInt16(flg)) % 31) == 0 else {
            throw CodecError.decompressionFailed
        }
        let headerLen = ((flg & 0x20) != 0) ? 6 : 2
        guard input.count >= headerLen + 4 else { throw CodecError.decompressionFailed }
        let deflateSlice = input[(input.startIndex + headerLen)..<(input.endIndex - 4)]

        var stream = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>.allocate(capacity: 1),
            dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
            src_size: 0,
            state: nil
        )
        let dummyDst = stream.dst_ptr
        defer { dummyDst.deallocate() }

        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw CodecError.decompressionFailed
        }
        defer { compression_stream_destroy(&stream) }

        var output = Data()
        let chunkSize = 64 * 1024
        var scratch = [UInt8](repeating: 0, count: chunkSize)

        let result: Result<Void, CodecError> = deflateSlice.withUnsafeBytes { srcBuf in
            guard let srcBase = srcBuf.bindMemory(to: UInt8.self).baseAddress else {
                return .failure(.decompressionFailed)
            }
            stream.src_ptr = srcBase
            stream.src_size = deflateSlice.count

            while true {
                let status: compression_status = scratch.withUnsafeMutableBufferPointer { dstBuf in
                    stream.dst_ptr = dstBuf.baseAddress!
                    stream.dst_size = chunkSize
                    return compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                }
                let produced = chunkSize - stream.dst_size
                if produced > 0 {
                    if output.count + produced > maxDecompressedBytes {
                        return .failure(.payloadTooLarge)
                    }
                    output.append(contentsOf: scratch[0..<produced])
                }
                switch status {
                case COMPRESSION_STATUS_OK:
                    continue
                case COMPRESSION_STATUS_END:
                    return .success(())
                default:
                    return .failure(.decompressionFailed)
                }
            }
        }
        switch result {
        case .success:
            return output
        case .failure(let err):
            throw err
        }
    }

    private static func adler32(_ data: Data) -> UInt32 {
        var s1: UInt32 = 1
        var s2: UInt32 = 0
        let mod: UInt32 = 65521
        for byte in data {
            s1 = (s1 + UInt32(byte)) % mod
            s2 = (s2 + s1) % mod
        }
        return (s2 << 16) | s1
    }
}
