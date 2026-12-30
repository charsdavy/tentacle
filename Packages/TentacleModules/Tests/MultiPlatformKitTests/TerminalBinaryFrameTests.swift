import XCTest
@testable import TerminalAPI

final class TerminalBinaryFrameTests: XCTestCase {
    func testSmallUncompressedOutputRoundTrip() throws {
        let payload = Data("hello world".utf8)
        let frame = TerminalBinaryFrame.encode(opcode: .output, sequence: 42, payload: payload, allowCompress: true)
        XCTAssertEqual(frame[2] & TerminalBinaryFrame.flagZlib, 0)

        let decoded = try TerminalBinaryFrame.decode(frame)
        XCTAssertEqual(decoded.opcode, .output)
        XCTAssertEqual(decoded.sequence, 42)
        XCTAssertEqual(decoded.payload, payload)
    }

    func testLargePayloadZlibCompressionRoundTrip() throws {
        let repeated = String(repeating: "ANSI terminal output line 1234567890\r\n", count: 200)
        let payload = Data(repeated.utf8)
        let frame = TerminalBinaryFrame.encode(opcode: .output, sequence: 99, payload: payload, allowCompress: true)
        XCTAssertNotEqual(frame[2] & TerminalBinaryFrame.flagZlib, 0)
        XCTAssertLessThan(frame.count, payload.count / 2)

        let decoded = try TerminalBinaryFrame.decode(frame)
        XCTAssertEqual(decoded.opcode, .output)
        XCTAssertEqual(decoded.sequence, 99)
        XCTAssertEqual(decoded.payload, payload)
    }

    func testInputAndAckBinaryEncoders() throws {
        let inputBytes = Data("ls -la\r".utf8)
        let inputFrame = TerminalBinaryFrame.encodeInput(leaseEpoch: 7, data: inputBytes)
        let decodedInput = try TerminalBinaryFrame.decode(inputFrame)
        XCTAssertEqual(decodedInput.opcode, .input)
        XCTAssertEqual(decodedInput.payload.count, 8 + inputBytes.count)
        XCTAssertEqual(Data(decodedInput.payload.dropFirst(8)), inputBytes)

        let ackFrame = TerminalBinaryFrame.encodeAck(sequence: 123, bytes: 65536)
        let decodedAck = try TerminalBinaryFrame.decode(ackFrame)
        XCTAssertEqual(decodedAck.opcode, .ack)
        XCTAssertEqual(decodedAck.sequence, 123)
        XCTAssertEqual(decodedAck.payload.count, 4)
    }

    func testSnapshotChunkDecoding() throws {
        let meta = Data(#"{"more":true,"generation":5,"truncated":false,"alternate":true,"snapshotCols":80,"snapshotRows":24}"#.utf8)
        let chunk = Data("\u{1b}[3Jhello".utf8)
        var payload = Data()
        var lenBE = UInt32(meta.count).bigEndian
        withUnsafeBytes(of: &lenBE) { payload.append(contentsOf: $0) }
        payload.append(meta)
        payload.append(chunk)

        let frame = TerminalBinaryFrame.encode(opcode: .snapshotChunk, sequence: 5, payload: payload, allowCompress: true)
        let decoded = try TerminalBinaryFrame.decode(frame)
        let (decodedMeta, decodedChunk) = try TerminalBinaryFrame.decodeSnapshotChunk(decoded.payload)
        XCTAssertTrue(decodedMeta.more)
        XCTAssertEqual(decodedMeta.generation, 5)
        XCTAssertEqual(decodedMeta.alternate, true)
        XCTAssertEqual(decodedMeta.snapshotCols, 80)
        XCTAssertEqual(decodedMeta.snapshotRows, 24)
        XCTAssertEqual(decodedChunk, chunk)
    }
}
