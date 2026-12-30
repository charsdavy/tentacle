import Foundation
import Network
import ConnectAPI
import TentacleKit

public enum LocalProxyError: LocalizedError, Sendable {
    case invalidPort
    case privilegedPort
    case unsupportedHost
    case listenerFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPort, .unsupportedHost:
            return L10n.string(.previewLocalhostUnsupported)
        case .privilegedPort:
            return L10n.string(.previewLocalhostPort)
        case .listenerFailed(let message):
            return L10n.string(.previewLocalhostStartFailed, message)
        }
    }
}

/// A loopback HTTP origin that should be tunnelled through the host. The local
/// proxy listens on a local loopback port and forwards requests to the host.
public struct LocalhostPreviewTarget: Sendable, Equatable {
    public let upstreamURL: URL
    public let previewURL: URL
    public let port: UInt16

    public init?(url: URL) {
        guard url.scheme?.lowercased() == "http",
              let host = url.host?.lowercased(),
              host == "localhost" || host == "127.0.0.1" || host == "0.0.0.0" || host == "::1" || host == "[::1]" else { return nil }
        let portValue = url.port ?? 80
        guard portValue > 0, let port = UInt16(exactly: portValue) else { return nil }
        if host == "0.0.0.0", var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.host = "127.0.0.1"
            self.upstreamURL = components.url ?? url
        } else {
            self.upstreamURL = url
        }
        self.previewURL = url
        self.port = port
    }

    public var canListen: Bool { port >= 1024 }

    public func previewURL(forLocalPort localPort: UInt16) -> URL {
        guard var components = URLComponents(url: upstreamURL, resolvingAgainstBaseURL: false) else {
            return previewURL
        }
        components.host = "127.0.0.1"
        components.port = Int(localPort)
        return components.url ?? previewURL
    }
}

/// A minimal HTTP/1.1 listener bound to 127.0.0.1 that forwards each request to
/// the host's loopback proxy. Connections are closed after one response, so the
/// implementation never needs to manage keep-alive state.
public final class LocalhostPreviewProxy: @unchecked Sendable {
    public typealias Handler = @Sendable (RemoteProxyRequest) async throws -> RemoteProxyResponse

    private static let maxHeaderBytes = 64 * 1024
    private static let maxBodyBytes = 8 << 20
    private static let receiveTimeout: DispatchTimeInterval = .seconds(15)

    // WebKit answers this origin-specific challenge in its private data store.
    // No credential in the URL, referrer, shared cookie jar or upstream request.
    private let password = UUID().uuidString + UUID().uuidString
    private static let realm = "Tentacle Preview"
    var authorization: String {
        "Basic " + Data("preview:\(password)".utf8).base64EncodedString()
    }

    public func credential(for challenge: URLAuthenticationChallenge) -> URLCredential? {
        let space = challenge.protectionSpace
        guard let port, challenge.previousFailureCount == 0, !space.isProxy(),
              space.authenticationMethod == NSURLAuthenticationMethodHTTPBasic,
              space.protocol == "http", space.host == "127.0.0.1", space.port == Int(port),
              space.realm == Self.realm else { return nil }
        return URLCredential(user: "preview", password: password, persistence: .forSession)
    }

    private let baseURL: URL
    private let handler: Handler
    private let queue = DispatchQueue(label: "com.tentacle.localhost-preview-proxy")
    private let lock = NSLock()
    private var listener: NWListener?
    private var boundPort: UInt16?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private var activeTasks: [UUID: Task<Void, Never>] = [:]

    public init(baseURL: URL, handler: @escaping Handler) {
        self.baseURL = baseURL
        self.handler = handler
    }

    deinit {
        stop()
    }

    public var port: UInt16? {
        lock.lock()
        defer { lock.unlock() }
        return boundPort
    }

    /// Starts listening on an ephemeral loopback port (works for privileged upstream ports
    /// such as :80 and avoids local port collisions on iOS/macOS).
    public func startEphemeral() async throws -> UInt16 {
        try await startListening(on: .any)
    }

    public func start(port: UInt16) async throws {
        guard port >= 1024 else { throw LocalProxyError.privilegedPort }
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
            throw LocalProxyError.invalidPort
        }
        _ = try await startListening(on: endpointPort)
    }

    private func startListening(on endpointPort: NWEndpoint.Port) async throws -> UInt16 {
        stop()
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: endpointPort)
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw LocalProxyError.listenerFailed(error.localizedDescription)
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }

        let events = AsyncStream<ListenerEvent> { continuation in
            let settled = LockedFlag()
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if settled.setOnce() {
                        continuation.yield(.ready)
                        continuation.finish()
                    }
                case .failed(let error):
                    if settled.setOnce() {
                        continuation.yield(.failed(error.localizedDescription))
                        continuation.finish()
                    }
                    self?.clearIfCurrent(listener: listener)
                case .cancelled:
                    if settled.setOnce() {
                        continuation.yield(.cancelled)
                        continuation.finish()
                    }
                    self?.clearIfCurrent(listener: listener)
                default:
                    break
                }
            }
            continuation.onTermination = { _ in
                if settled.setOnce() {
                    listener.cancel()
                }
            }
        }

        install(listener: listener, port: endpointPort == .any ? nil : endpointPort.rawValue)
        listener.start(queue: queue)
        for await event in events {
            switch event {
            case .ready:
                guard let resolvedPort = listener.port?.rawValue, resolvedPort > 0 else {
                    stop()
                    throw LocalProxyError.listenerFailed(L10n.string(.previewLocalhostMissingPort))
                }
                guard confirmBoundPort(for: listener, port: resolvedPort) else {
                    listener.cancel()
                    throw LocalProxyError.listenerFailed(L10n.string(.previewLocalhostListenerStopped))
                }
                return resolvedPort
            case .failed(let message):
                clearIfCurrent(listener: listener)
                throw LocalProxyError.listenerFailed(message)
            case .cancelled:
                clearIfCurrent(listener: listener)
                throw LocalProxyError.listenerFailed(L10n.string(.previewLocalhostListenerStopped))
            }
        }
        clearIfCurrent(listener: listener)
        throw LocalProxyError.listenerFailed(L10n.string(.previewLocalhostListenerStopped))
    }

    public func stop() {
        lock.lock()
        let current = listener
        listener = nil
        boundPort = nil
        let connections = Array(activeConnections.values)
        activeConnections.removeAll()
        let tasks = Array(activeTasks.values)
        activeTasks.removeAll()
        lock.unlock()

        current?.cancel()
        for task in tasks {
            task.cancel()
        }
        for connection in connections {
            connection.cancel()
        }
    }

    private func install(listener: NWListener, port: UInt16?) {
        lock.lock()
        self.listener = listener
        self.boundPort = port
        lock.unlock()
    }

    private func confirmBoundPort(for listener: NWListener, port: UInt16) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard self.listener === listener else { return false }
        self.boundPort = port
        return true
    }

    private func clearIfCurrent(listener: NWListener) {
        lock.lock()
        if self.listener === listener {
            self.listener = nil
            self.boundPort = nil
        }
        lock.unlock()
    }

    private func registerConnection(_ connection: NWConnection) {
        lock.lock()
        activeConnections[ObjectIdentifier(connection)] = connection
        lock.unlock()
    }

    private func unregisterAndCancel(_ connection: NWConnection) {
        lock.lock()
        activeConnections.removeValue(forKey: ObjectIdentifier(connection))
        lock.unlock()
        connection.cancel()
    }

    private final class LockedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false

        func setOnce() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if value { return false }
            value = true
            return true
        }
    }

    private final class TimeoutHandle: @unchecked Sendable {
        private let workItem: DispatchWorkItem
        init(_ workItem: DispatchWorkItem) {
            self.workItem = workItem
        }
        func cancel() {
            workItem.cancel()
        }
    }

    private enum ListenerEvent: Sendable {
        case ready
        case failed(String)
        case cancelled
    }

    private enum ParseResult {
        case needMore(sendContinue: Bool)
        case failure(Int, String)
        case request(RemoteProxyRequest)
    }

    private func accept(_ connection: NWConnection) {
        registerConnection(connection)
        let workItem = DispatchWorkItem { [weak self, weak connection] in
            guard let connection else { return }
            self?.unregisterAndCancel(connection)
        }
        let timeout = TimeoutHandle(workItem)
        queue.asyncAfter(deadline: .now() + Self.receiveTimeout, execute: workItem)
        connection.start(queue: queue)
        receive(connection, buffer: Data(), continueSent: false, timeout: timeout)
    }

    private func receive(
        _ connection: NWConnection,
        buffer: Data,
        continueSent: Bool,
        timeout: TimeoutHandle
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else {
                timeout.cancel()
                connection.cancel()
                return
            }
            var buffer = buffer
            if let data, !data.isEmpty {
                buffer.append(data)
            }
            var continueSent = continueSent
            switch Self.parse(buffer, baseURL: baseURL, localPort: port, authorization: authorization) {
            case .needMore(let shouldContinue):
                if buffer.count > Self.maxHeaderBytes + Self.maxBodyBytes {
                    timeout.cancel()
                    sendError(status: 413, message: "Request is too large", to: connection)
                    return
                }
                if isComplete || error != nil {
                    timeout.cancel()
                    unregisterAndCancel(connection)
                    return
                }
                if shouldContinue && !continueSent {
                    continueSent = true
                    connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .contentProcessed { _ in })
                }
                receive(connection, buffer: buffer, continueSent: continueSent, timeout: timeout)
            case .failure(let status, let message):
                timeout.cancel()
                sendError(status: status, message: message, to: connection)
            case .request(let request):
                timeout.cancel()
                forward(request, to: connection)
            }
        }
    }

    private func forward(_ request: RemoteProxyRequest, to connection: NWConnection) {
        let taskID = UUID()
        let task = Task { [weak self] in
            defer {
                self?.removeTask(id: taskID)
            }
            guard let self, !Task.isCancelled else {
                self?.unregisterAndCancel(connection)
                return
            }
            do {
                let response = try await handler(request)
                guard !Task.isCancelled else {
                    unregisterAndCancel(connection)
                    return
                }
                write(response, to: connection)
            } catch {
                guard !Task.isCancelled else {
                    unregisterAndCancel(connection)
                    return
                }
                sendError(status: 502, message: error.localizedDescription, to: connection)
            }
        }
        lock.lock()
        activeTasks[taskID] = task
        lock.unlock()
    }

    private func removeTask(id: UUID) {
        lock.lock()
        activeTasks.removeValue(forKey: id)
        lock.unlock()
    }

    private func write(_ response: RemoteProxyResponse, to connection: NWConnection) {
        let omitBody = response.status == 204 || response.status == 304
        let body = omitBody ? Data() : response.body
        let isRedirect = (300..<400).contains(response.status)
        let localPort = port
        var head = "HTTP/1.1 \(response.status) \(Self.reason(for: response.status))\r\n"
        for (name, values) in response.headers {
            let lower = name.lowercased()
            if Self.isHopByHopHeader(name) || lower == "www-authenticate" || lower == "content-length" || lower == "connection" {
                continue
            }
            for rawValue in values {
                let value: String
                if isRedirect, lower == "location", let localPort {
                    value = Self.rewrittenRedirectLocation(rawValue, baseURL: baseURL, localPort: localPort)
                } else {
                    value = rawValue
                }
                let safeName = Self.sanitizeHeader(name)
                let safeValue = Self.sanitizeHeader(value)
                guard !safeName.isEmpty, !safeValue.isEmpty else { continue }
                head += "\(safeName): \(safeValue)\r\n"
            }
        }
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(body)
        connection.send(
            content: payload,
            contentContext: .finalMessage,
            isComplete: true,
            completion: .contentProcessed { [weak self] _ in
                self?.unregisterAndCancel(connection)
            }
        )
    }

    private func sendError(status: Int, message: String, to connection: NWConnection) {
        let body = Data((message + "\n").utf8)
        let challenge = status == 401 ? "WWW-Authenticate: Basic realm=\"\(Self.realm)\"\r\n" : ""
        let head = "HTTP/1.1 \(status) \(Self.reason(for: status))\r\n"
            + challenge
            + "Content-Type: text/plain; charset=utf-8\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Connection: close\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(body)
        connection.send(
            content: payload,
            contentContext: .finalMessage,
            isComplete: true,
            completion: .contentProcessed { [weak self] _ in
                self?.unregisterAndCancel(connection)
            }
        )
    }

    static func rewrittenRedirectLocation(_ rawLocation: String, baseURL: URL, localPort: UInt16) -> String {
        let trimmed = rawLocation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let locationURL = URL(string: trimmed),
              let scheme = locationURL.scheme?.lowercased(), scheme == "http",
              let host = locationURL.host?.lowercased(),
              isLoopbackHost(host) else {
            return rawLocation
        }
        let upstreamPort = baseURL.port ?? 80
        let locationPort = locationURL.port ?? 80
        guard locationPort == upstreamPort, localPort != upstreamPort else {
            return rawLocation
        }
        guard var components = URLComponents(url: locationURL, resolvingAgainstBaseURL: false) else {
            return rawLocation
        }
        components.host = "127.0.0.1"
        components.port = Int(localPort)
        return components.string ?? rawLocation
    }

    private static func isLoopbackHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        return lower == "localhost" || lower == "127.0.0.1" || lower == "0.0.0.0" || lower == "::1" || lower == "[::1]"
    }

    private static func parse(_ data: Data, baseURL: URL, localPort: UInt16?, authorization: String) -> ParseResult {
        let delimiter = Data("\r\n\r\n".utf8)
        guard let headerRange = data.range(of: delimiter) else {
            return data.count > maxHeaderBytes ? .failure(431, "Request headers are too large") : .needMore(sendContinue: false)
        }
        let headerData = data[..<headerRange.lowerBound]
        guard headerData.count <= maxHeaderBytes else {
            return .failure(431, "Request headers are too large")
        }
        let headerText = String(decoding: headerData, as: UTF8.self)
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return .failure(400, "Malformed request") }
        let parts = requestLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3 else { return .failure(400, "Malformed request line") }
        let method = String(parts[0]).uppercased()
        let target = String(parts[1])

        var headers: [String: [String]] = [:]
        var canonicalHeaders: [String: [String]] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if !name.isEmpty {
                headers[name, default: []].append(value)
                canonicalHeaders[name.lowercased(), default: []].append(value)
            }
        }

        guard let localPort, canonicalHeaders["host"] == ["127.0.0.1:\(localPort)"] else {
            return .failure(403, "Invalid preview host")
        }
        let origin = "http://127.0.0.1:\(localPort)"
        if let origins = canonicalHeaders["origin"], origins != [origin] {
            return .failure(403, "Cross-origin preview request")
        }
        if let sites = canonicalHeaders["sec-fetch-site"], sites != ["same-origin"] && sites != ["none"] {
            return .failure(403, "Cross-site preview request")
        }
        guard canonicalHeaders["authorization"] == [authorization] else {
            return .failure(401, "Preview authentication required")
        }
        if !["GET", "HEAD"].contains(method), canonicalHeaders["origin"] != [origin] {
            return .failure(403, "Missing preview origin")
        }

        let upgradeValues = canonicalHeaders["upgrade"] ?? []
        let connectionValues = canonicalHeaders["connection"] ?? []
        let hasUpgrade = !upgradeValues.isEmpty || connectionValues.contains { value in
            value.split(separator: ",").contains { $0.trimmingCharacters(in: .whitespaces).lowercased() == "upgrade" }
        }
        if hasUpgrade {
            return .failure(501, "WebSocket previews are not supported")
        }

        let transferEncodingValues = canonicalHeaders["transfer-encoding"] ?? []
        if transferEncodingValues.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            return .failure(501, "Transfer-Encoding request bodies are not supported")
        }

        let contentLengthValues = canonicalHeaders["content-length"] ?? []
        var contentLength = 0
        if !contentLengthValues.isEmpty {
            var parsedLength: Int?
            for rawValue in contentLengthValues {
                for item in rawValue.split(separator: ",") {
                    let trimmed = item.trimmingCharacters(in: .whitespaces)
                    guard !trimmed.isEmpty, trimmed.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                        return .failure(400, "Invalid Content-Length")
                    }
                    guard let value = Int(trimmed) else {
                        return .failure(413, "Request body is too large")
                    }
                    if let existing = parsedLength, existing != value {
                        return .failure(400, "Conflicting Content-Length headers")
                    }
                    parsedLength = value
                }
            }
            contentLength = parsedLength ?? 0
        }
        guard contentLength >= 0, contentLength <= maxBodyBytes else {
            return .failure(413, "Request body is too large")
        }

        guard let url = requestURL(target: target, baseURL: baseURL, localPort: localPort) else {
            return .failure(400, "Invalid request target")
        }

        let bodyStart = headerRange.upperBound
        if data.count < bodyStart + contentLength {
            let wantsContinue = (canonicalHeaders["expect"] ?? []).contains {
                $0.trimmingCharacters(in: .whitespaces).lowercased() == "100-continue"
            }
            return .needMore(sendContinue: wantsContinue)
        }

        let body = data[bodyStart..<(bodyStart + contentLength)]
        var forwarded: [String: [String]] = [:]
        for (name, values) in headers {
            let lower = name.lowercased()
            if isHopByHopHeader(name) || lower == "authorization" || lower == "host" || lower == "content-length" ||
                lower == "accept-encoding" || lower == "expect" {
                continue
            }
            forwarded[name] = values
        }
        return .request(RemoteProxyRequest(
            url: url.absoluteString,
            method: method,
            headers: forwarded,
            body: Data(body)
        ))
    }

    static func requestURL(target: String, baseURL: URL, localPort: UInt16? = nil) -> URL? {
        if target == "*" { return baseURL }

        // Strip any stray fragment from the request-target.
        let withoutFragment: String
        if let hash = target.firstIndex(of: "#") {
            withoutFragment = String(target[..<hash])
        } else {
            withoutFragment = target
        }

        var pathPart: String
        var queryPart: String?

        if withoutFragment.lowercased().hasPrefix("http://") || withoutFragment.lowercased().hasPrefix("https://") {
            // Absolute-form targets must stay locked to this proxy's baseURL origin
            // (or local proxy loopback port) — never allow hopping to arbitrary remote ports.
            guard let parsed = URLComponents(string: withoutFragment),
                  parsed.scheme?.lowercased() == "http",
                  let host = parsed.host?.lowercased(),
                  isLoopbackHost(host) else {
                return nil
            }
            let targetPort = parsed.port ?? 80
            let allowedUpstreamPort = baseURL.port ?? 80
            let matchesUpstream = targetPort == allowedUpstreamPort
            let matchesLocal = localPort.map { Int($0) == targetPort } ?? false
            guard matchesUpstream || matchesLocal else {
                return nil
            }
            pathPart = parsed.percentEncodedPath.isEmpty ? "/" : parsed.percentEncodedPath
            queryPart = parsed.percentEncodedQuery
        } else {
            let pieces = withoutFragment.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            pathPart = String(pieces[0])
            guard pathPart.hasPrefix("/") else { return nil }
            queryPart = pieces.count > 1 ? String(pieces[1]) : nil
        }

        guard let safePath = normalizedPercentEncoded(pathPart, allowed: .urlPathAllowed) else {
            return nil
        }
        let safeQuery: String?
        if let queryPart {
            guard let normalized = normalizedPercentEncoded(queryPart, allowed: .urlQueryAllowed) else {
                return nil
            }
            safeQuery = normalized
        } else {
            safeQuery = nil
        }

        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return nil }
        components.percentEncodedPath = safePath
        components.percentEncodedQuery = safeQuery
        components.fragment = nil
        return components.url
    }

    /// Preserves valid `%XX` escapes while safely percent-encoding any raw characters
    /// (such as `[`, `]`, `{`, `}`, spaces, or stray `%`) so assigning to
    /// `URLComponents.percentEncodedPath/Query` can never trap with SIGTRAP.
    private static func normalizedPercentEncoded(_ raw: String, allowed: CharacterSet) -> String? {
        let bytes = Array(raw.utf8)
        var result = String()
        result.reserveCapacity(bytes.count)

        func isHex(_ byte: UInt8) -> Bool {
            (byte >= 0x30 && byte <= 0x39)
                || (byte >= 0x41 && byte <= 0x46)
                || (byte >= 0x61 && byte <= 0x66)
        }

        var i = 0
        while i < bytes.count {
            let byte = bytes[i]
            if byte == 0 {
                return nil
            }
            if byte == 0x25 { // '%'
                if i + 2 < bytes.count, isHex(bytes[i + 1]), isHex(bytes[i + 2]) {
                    result.append(Character(UnicodeScalar(byte)))
                    result.append(Character(UnicodeScalar(bytes[i + 1])))
                    result.append(Character(UnicodeScalar(bytes[i + 2])))
                    i += 3
                    continue
                }
                result += "%25"
                i += 1
                continue
            }
            let scalar = UnicodeScalar(byte)
            if byte < 0x80, allowed.contains(scalar) {
                result.append(Character(scalar))
            } else {
                result += String(format: "%%%02X", byte)
            }
            i += 1
        }
        return result
    }

    private static func isHopByHopHeader(_ name: String) -> Bool {
        switch name.lowercased() {
        case "connection", "proxy-connection", "keep-alive", "transfer-encoding",
             "te", "trailer", "upgrade", "proxy-authenticate", "proxy-authorization":
            return true
        default:
            return false
        }
    }

    private static func sanitizeHeader(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }

    private static func reason(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 201: return "Created"
        case 204: return "No Content"
        case 301: return "Moved Permanently"
        case 302: return "Found"
        case 303: return "See Other"
        case 304: return "Not Modified"
        case 307: return "Temporary Redirect"
        case 308: return "Permanent Redirect"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 413: return "Payload Too Large"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 501: return "Not Implemented"
        case 502: return "Bad Gateway"
        case 503: return "Service Unavailable"
        default: return "Response"
        }
    }
}
