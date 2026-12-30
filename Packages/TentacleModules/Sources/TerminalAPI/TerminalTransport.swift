import Foundation
import TentacleKit
import ConnectAPI

public struct WriterLease: Decodable, Sendable {
    public let attachmentId: String
    public let leaseEpoch: Int
    public let expiresAt: String
}
public struct TerminalEvent: Decodable, Sendable {
    public let type: String
    public let attachmentId: String?
    public let epoch: String?
    public let sequence: Int?
    public let more: Bool?
    public let data: String?
    public var rawData: Data? = nil
    public let writer: WriterLease?
    public let message: String?
    public let code: String?
    public let cols: Int?
    public let rows: Int?
    public let cwd: String?
    public let gitBranch: String?
    public let resumeAgent: String?
    public let resumeNonce: String?
    public let agent: String?
    public let tokenUsage: RemoteSessionTokenUsage?
    public let desktopAttached: Bool?
    public let layoutDriver: String?
    public let driverDevice: String?
    public let alternate: Bool?
    public let mouseTracking: Bool?
    public let source: String?
    public let streamToken: String?
    public let resumed: Bool?
    public let generation: Int?
    public let coverageEpoch: Int?
    public let binary: Bool?
    public let flow: Bool?
    public let truncated: Bool?
    public let snapshotCols: Int?
    public let snapshotRows: Int?
    public let exitCode: Int?
    public let alertKind: String?
    public let alertTitle: String?
    public let alertBody: String?

    public init(
        type: String,
        attachmentId: String? = nil,
        epoch: String? = nil,
        sequence: Int? = nil,
        more: Bool? = nil,
        data: String? = nil,
        rawData: Data? = nil,
        writer: WriterLease? = nil,
        message: String? = nil,
        code: String? = nil,
        cols: Int? = nil,
        rows: Int? = nil,
        cwd: String? = nil,
        gitBranch: String? = nil,
        resumeAgent: String? = nil,
        resumeNonce: String? = nil,
        agent: String? = nil,
        tokenUsage: RemoteSessionTokenUsage? = nil,
        desktopAttached: Bool? = nil,
        layoutDriver: String? = nil,
        driverDevice: String? = nil,
        alternate: Bool? = nil,
        mouseTracking: Bool? = nil,
        source: String? = nil,
        streamToken: String? = nil,
        resumed: Bool? = nil,
        generation: Int? = nil,
        coverageEpoch: Int? = nil,
        binary: Bool? = nil,
        flow: Bool? = nil,
        truncated: Bool? = nil,
        snapshotCols: Int? = nil,
        snapshotRows: Int? = nil,
        exitCode: Int? = nil,
        alertKind: String? = nil,
        alertTitle: String? = nil,
        alertBody: String? = nil
    ) {
        self.type = type
        self.attachmentId = attachmentId
        self.epoch = epoch
        self.sequence = sequence
        self.more = more
        self.data = data
        self.rawData = rawData
        self.writer = writer
        self.message = message
        self.code = code
        self.cols = cols
        self.rows = rows
        self.cwd = cwd
        self.gitBranch = gitBranch
        self.resumeAgent = resumeAgent
        self.resumeNonce = resumeNonce
        self.agent = agent
        self.tokenUsage = tokenUsage
        self.desktopAttached = desktopAttached
        self.layoutDriver = layoutDriver
        self.driverDevice = driverDevice
        self.alternate = alternate
        self.mouseTracking = mouseTracking
        self.source = source
        self.streamToken = streamToken
        self.resumed = resumed
        self.generation = generation
        self.coverageEpoch = coverageEpoch
        self.binary = binary
        self.flow = flow
        self.truncated = truncated
        self.snapshotCols = snapshotCols
        self.snapshotRows = snapshotRows
        self.exitCode = exitCode
        self.alertKind = alertKind
        self.alertTitle = alertTitle
        self.alertBody = alertBody
    }

    private enum CodingKeys: String, CodingKey {
        case type, attachmentId, epoch, sequence, more, data, writer, message, code
        case resumeAgent, resumeNonce, cols, rows, cwd, gitBranch, agent, tokenUsage, desktopAttached
        case layoutDriver, driverDevice, alternate, mouseTracking, source
        case streamToken, resumed, generation, coverageEpoch, binary, flow
        case truncated, snapshotCols, snapshotRows, exitCode
        case alertKind, alertTitle, alertBody
    }
}
public struct TerminalCommand: Encodable, Sendable {
    public let type: String
    public var takeover: Bool? = nil
    public var force: Bool? = nil
    public var leaseEpoch: Int? = nil
    public var data: String? = nil
    public var rawData: Data? = nil
    public var cols: Int? = nil
    public var rows: Int? = nil
    public var nonce: String? = nil
    public var intent: String? = nil
    public var mode: String? = nil
    public var bytes: Int? = nil
    public var sequence: UInt64? = nil

    private enum CodingKeys: String, CodingKey {
        case type, takeover, force, leaseEpoch, data, cols, rows, nonce, intent, mode, bytes
    }

    public init(
        type: String,
        takeover: Bool? = nil,
        force: Bool? = nil,
        leaseEpoch: Int? = nil,
        data: String? = nil,
        rawData: Data? = nil,
        cols: Int? = nil,
        rows: Int? = nil,
        intent: String? = nil,
        mode: String? = nil,
        bytes: Int? = nil,
        sequence: UInt64? = nil
    ) {
        self.type = type
        self.takeover = takeover
        self.force = force
        self.leaseEpoch = leaseEpoch
        self.data = data
        self.rawData = rawData
        self.cols = cols
        self.rows = rows
        self.intent = intent
        self.mode = mode
        self.bytes = bytes
        self.sequence = sequence
    }
}
public final class TerminalTransport: Sendable {
    private let client: HostClient
    private let task: URLSessionWebSocketTask
    private let viaTailscaleProxy: Bool
    private let heartbeat: Task<Void, Never>
    private let activity = TransportActivity()
    private let binaryActive = AtomicBoolFlag()

    public init(
        client: HostClient,
        sessionId: String,
        clientId: String,
        device: String? = nil,
        deviceName: String? = nil,
        cols: Int? = nil,
        rows: Int? = nil,
        fit: Bool? = nil,
        intent: String? = nil,
        binary: Bool = true,
        flow: Bool = true,
        resumeToken: String? = nil,
        resumeSequence: UInt64? = nil,
        resumeEpoch: UInt64? = nil,
        resumeCols: Int? = nil,
        resumeRows: Int? = nil
    ) async throws {
        self.client = client
        let activeSession = try await client.activeSession()
        var request = try await client.routedRequest("v1/sessions/\(sessionId)/terminal", timeout: 15)
        guard let url = request.url, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw ServiceError(L10n.string(.errorTerminalInvalidURL)) }
        components.scheme = url.scheme == "https" ? "wss" : "ws"
        var items = [URLQueryItem(name: "clientId", value: clientId)]
        if let device, !device.isEmpty {
            items.append(URLQueryItem(name: "device", value: device))
        }
        if let deviceName, !deviceName.isEmpty {
            items.append(URLQueryItem(name: "deviceName", value: deviceName))
        }
        if let cols, let rows, cols > 0, rows > 0 {
            items.append(URLQueryItem(name: "cols", value: String(cols)))
            items.append(URLQueryItem(name: "rows", value: String(rows)))
        }
        if let fit {
            items.append(URLQueryItem(name: "fit", value: fit ? "1" : "0"))
        }
        if let intent, !intent.isEmpty {
            items.append(URLQueryItem(name: "intent", value: intent))
        }
        items.append(URLQueryItem(name: "stream", value: "1"))
        if binary {
            items.append(URLQueryItem(name: "binary", value: "1"))
        }
        if flow {
            items.append(URLQueryItem(name: "flow", value: "1"))
        }
        if let resumeToken, !resumeToken.isEmpty, let resumeSequence, resumeSequence > 0 {
            items.append(URLQueryItem(name: "resume", value: resumeToken))
            items.append(URLQueryItem(name: "sequence", value: String(resumeSequence)))
            if let resumeEpoch, resumeEpoch > 0 {
                items.append(URLQueryItem(name: "resumeEpoch", value: String(resumeEpoch)))
            }
            if let resumeCols, let resumeRows, resumeCols > 0, resumeRows > 0 {
                items.append(URLQueryItem(name: "resumeCols", value: String(resumeCols)))
                items.append(URLQueryItem(name: "resumeRows", value: String(resumeRows)))
            }
        }
        components.queryItems = items
        guard let socketURL = components.url else { throw ServiceError(L10n.string(.errorTerminalInvalidURL)) }
        request.url = socketURL
        viaTailscaleProxy = activeSession !== client.session
        task = activeSession.webSocketTask(with: request)
        // Modern Hosts chunk every frame to <= 48 KiB; keep a 4 MiB safety ceiling
        // for legacy Hosts while protecting iOS memory against unbounded frames.
        task.maximumMessageSize = 4 * 1024 * 1024
        task.resume()
        let socket = task
        let tracker = activity
        heartbeat = Task {
            var lastPingAt = ContinuousClock.now
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
                let now = ContinuousClock.now
                let lastReceived = await tracker.lastReceived
                // Skip redundant pings while output is actively arriving, but still verify
                // upstream liveness at least every 20 seconds.
                if lastReceived.duration(to: now) < .seconds(8) && lastPingAt.duration(to: now) < .seconds(20) {
                    continue
                }
                let outcome = await Self.sendPing(on: socket, timeout: .seconds(8))
                guard !Task.isCancelled else { return }
                switch outcome {
                case .pong:
                    lastPingAt = .now
                    await tracker.markReceived()
                case .failed:
                    socket.cancel(with: .goingAway, reason: nil)
                    return
                case .timedOut:
                    // On congested cellular/DERP links, a pong can queue behind a large output burst.
                    // Keep the socket alive if frames arrived during the ping window.
                    let latestReceived = await tracker.lastReceived
                    if latestReceived > lastReceived {
                        lastPingAt = .now
                    } else {
                        socket.cancel(with: .goingAway, reason: nil)
                        return
                    }
                }
            }
        }
    }

    /// Actively checks whether the WebSocket is still alive (used on quick iOS foreground resume).
    public func probe(timeout: Duration = .seconds(3)) async -> Bool {
        let outcome = await Self.sendPing(on: task, timeout: timeout)
        if outcome == .pong {
            await activity.markReceived()
            return true
        }
        return false
    }

    public func receive(timeout: Duration? = nil) async throws -> TerminalEvent {
        let data: Data
        let message: URLSessionWebSocketTask.Message
        let timedOutFlag = TimedOutFlag()
        let watchdog: Task<Void, Never>?
        if let timeout {
            let socket = task
            watchdog = Task {
                do { try await Task.sleep(for: timeout) } catch { return }
                timedOutFlag.mark()
                socket.cancel(with: .goingAway, reason: nil)
            }
        } else {
            watchdog = nil
        }
        defer { watchdog?.cancel() }

        do {
            message = try await task.receive()
            await activity.markReceived()
        } catch {
            if timedOutFlag.isMarked {
                throw URLError(.timedOut)
            }
            if await client.didRejectCertificatePin() {
                throw ServiceError(L10n.string(.errorHostIdentityMismatch), retryable: false)
            }
            if let status = (task.response as? HTTPURLResponse)?.statusCode {
                if status == 410 {
                    throw ServiceError(L10n.string(.errorTerminalSessionGone), retryable: false, httpStatus: 410, code: "SESSION_LOST")
                }
                if [401, 403, 404, 426].contains(status) {
                    throw ServiceError(L10n.string(.errorTerminalRejectedHTTP, Int64(status)))
                }
            }
            throw HostClient.transportError(error, viaTailscaleProxy: viaTailscaleProxy)
        }
        switch message {
        case .data(let value):
            if value.first == TerminalBinaryFrame.version {
                let frame = try TerminalBinaryFrame.decode(value)
                switch frame.opcode {
                case .output:
                    return TerminalEvent(
                        type: "output",
                        sequence: Int(clamping: frame.sequence),
                        rawData: frame.payload
                    )
                case .snapshotChunk:
                    let (meta, chunkData) = try TerminalBinaryFrame.decodeSnapshotChunk(frame.payload)
                    return TerminalEvent(
                        type: "scrollback",
                        more: meta.more,
                        rawData: chunkData,
                        alternate: meta.alternate,
                        generation: meta.generation,
                        truncated: meta.truncated,
                        snapshotCols: meta.snapshotCols,
                        snapshotRows: meta.snapshotRows
                    )
                default:
                    throw ServiceError(L10n.string(.errorTerminalUnknownMessage))
                }
            }
            data = value
        case .string(let value):
            data = Data(value.utf8)
        @unknown default:
            throw ServiceError(L10n.string(.errorTerminalUnknownMessage))
        }
        let decoded = try JSONDecoder().decode(TerminalEvent.self, from: data)
        if decoded.type == "ready" && decoded.binary == true {
            binaryActive.set(true)
        }
        return decoded
    }

    public func send(_ command: TerminalCommand) async throws {
        if binaryActive.get() {
            switch command.type {
            case "input":
                if let lease = command.leaseEpoch {
                    let raw = command.rawData ?? command.data.flatMap { Data(base64Encoded: $0) }
                    if let raw {
                        let frame = TerminalBinaryFrame.encodeInput(leaseEpoch: lease, data: raw)
                        try await task.send(.data(frame))
                        return
                    }
                }
            case "terminal.reply":
                let raw = command.rawData ?? command.data.flatMap { Data(base64Encoded: $0) }
                if let raw {
                    let frame = TerminalBinaryFrame.encodeProtocolReply(raw)
                    try await task.send(.data(frame))
                    return
                }
            case "ack":
                if let bytes = command.bytes {
                    let frame = TerminalBinaryFrame.encodeAck(sequence: command.sequence ?? 0, bytes: bytes)
                    try await task.send(.data(frame))
                    return
                }
            default:
                break
            }
        }
        var jsonCommand = command
        if jsonCommand.data == nil, let raw = jsonCommand.rawData {
            jsonCommand.data = raw.base64EncodedString()
        }
        let data = try JSONEncoder().encode(jsonCommand)
        try await task.send(.string(String(decoding: data, as: UTF8.self)))
    }

    deinit { heartbeat.cancel(); task.cancel(with: .goingAway, reason: nil) }
    public func close() { heartbeat.cancel(); task.cancel(with: .goingAway, reason: nil) }

    fileprivate enum PingOutcome: Sendable {
        case pong
        case failed
        case timedOut
    }

    private static func sendPing(on socket: URLSessionWebSocketTask, timeout: Duration) async -> PingOutcome {
        let gate = PingContinuationGate()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                gate.install(continuation)
                let timer = Task {
                    do { try await Task.sleep(for: timeout) } catch { return }
                    gate.finish(.timedOut)
                }
                socket.sendPing { error in
                    timer.cancel()
                    gate.finish(error == nil ? .pong : .failed)
                }
            }
        } onCancel: {
            gate.finish(.failed)
        }
    }
}

private actor TransportActivity {
    private(set) var lastReceived: ContinuousClock.Instant = .now
    func markReceived() { lastReceived = .now }
}

private final class AtomicBoolFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
    func set(_ newValue: Bool) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

private final class TimedOutFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var marked = false
    var isMarked: Bool {
        lock.lock()
        defer { lock.unlock() }
        return marked
    }
    func mark() {
        lock.lock()
        marked = true
        lock.unlock()
    }
}

private final class PingContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<TerminalTransport.PingOutcome, Never>?
    private var completed = false
    private var pendingOutcome: TerminalTransport.PingOutcome?

    func install(_ continuation: CheckedContinuation<TerminalTransport.PingOutcome, Never>) {
        lock.lock()
        if let outcome = pendingOutcome {
            pendingOutcome = nil
            completed = true
            lock.unlock()
            continuation.resume(returning: outcome)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func finish(_ outcome: TerminalTransport.PingOutcome) {
        lock.lock()
        if completed {
            lock.unlock()
            return
        }
        completed = true
        if let continuation {
            self.continuation = nil
            lock.unlock()
            continuation.resume(returning: outcome)
        } else {
            pendingOutcome = outcome
            lock.unlock()
        }
    }
}
