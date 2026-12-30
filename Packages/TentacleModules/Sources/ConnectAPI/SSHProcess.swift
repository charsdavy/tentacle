#if os(macOS)
import Foundation
import Darwin
import os
import TentacleKit

/// Owns only the child and private files it created; never closes an existing SSH master.
final class SSHProcess {
    private struct Children {
        var quitting = false
        var active: [ObjectIdentifier: (Process, URL)] = [:]
    }
    private static let children = OSAllocatedUnfairLock(initialState: Children())
    let process = Process()
    let directory: URL
    private let output: URL
    private let errors: URL

    init(arguments: [String], input: Data? = nil, directory: URL = URL(fileURLWithPath: "/tmp/tssh-" + UUID().uuidString)) throws {
        self.directory = directory
        output = directory.appendingPathComponent("out")
        errors = directory.appendingPathComponent("err")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            for url in [output, errors] {
                guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw ServiceError(L10n.string(.errorSSHCreateFilesFailed)) }
            }
            let stdout = try FileHandle(forWritingTo: output), stderr = try FileHandle(forWritingTo: errors)
            defer { try? stdout.close(); try? stderr.close() }
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = arguments
            process.standardOutput = stdout; process.standardError = stderr
            // A regular private file avoids blocking if the remote never consumes stdin.
            if let input {
                let path = directory.appendingPathComponent("in")
                guard FileManager.default.createFile(atPath: path.path, contents: input, attributes: [.posixPermissions: 0o600]) else { throw ServiceError(L10n.string(.errorSSHCreateAuthInputFailed)) }
                let stdin = try FileHandle(forReadingFrom: path)
                defer { try? stdin.close() }
                process.standardInput = stdin
                try launch()
            } else { process.standardInput = FileHandle.nullDevice; try launch() }
        } catch { try? FileManager.default.removeItem(at: directory); throw error }
    }
    deinit { stop() }

    private func launch() throws {
        let id = ObjectIdentifier(process)
        process.terminationHandler = { _ in
            Self.children.withLock { _ = $0.active.removeValue(forKey: id) }
        }
        try Self.children.withLock { [process, directory] children in
            guard !children.quitting else { throw CancellationError() }
            try process.run()
            children.active[id] = (process, directory)
        }
    }

    static func stopAllForQuit() {
        let active = children.withLock { children in
            children.quitting = true
            return Array(children.active.values)
        }
        for (child, _) in active where child.isRunning { child.terminate() }
        let deadline = ContinuousClock.now + .seconds(1)
        while active.contains(where: { $0.0.isRunning }), ContinuousClock.now < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        for (child, directory) in active {
            if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            child.waitUntilExit()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    func stop() {
        let child = process
        if child.isRunning {
            child.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            }
        }
        try? FileManager.default.removeItem(at: directory)
    }
    func checkOutputLimit() throws {
        for path in [output, errors] {
            let size = try FileManager.default.attributesOfItem(atPath: path.path)[.size] as? NSNumber
            guard (size?.intValue ?? 0) <= 65536 else { throw ServiceError(L10n.string(.errorSSHOutputExceeded)) }
        }
    }
    func failure() -> ServiceError {
        let handle = try? FileHandle(forReadingFrom: errors)
        defer { try? handle?.close() }
        let data = (try? handle?.read(upToCount: 4096)) ?? Data()
        let diagnostic = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return ServiceError(L10n.string(.errorSSHConnectionFailed) + (diagnostic.isEmpty ? "" : "\n" + diagnostic))
    }
    static func command(arguments: [String], input: Data, directory: URL = URL(fileURLWithPath: "/tmp/tssh-" + UUID().uuidString)) async throws -> Data {
        try Task.checkCancellation()
        let child = try SSHProcess(arguments: arguments, input: input, directory: directory)
        defer { child.stop() }
        let deadline = ContinuousClock.now + .seconds(20)
        while child.process.isRunning {
            try Task.checkCancellation()
            try child.checkOutputLimit()
            guard ContinuousClock.now < deadline else { throw ServiceError(L10n.string(.errorSSHConnectionTimeout)) }
            try await Task.sleep(for: .milliseconds(40))
        }
        try Task.checkCancellation()
        try child.checkOutputLimit()
        guard child.process.terminationStatus == 0 else { throw child.failure() }
        return try Data(contentsOf: child.output)
    }
}

extension HostClient {
    public static func closeSSHProcessesForApplicationExit() async {
        await Task.detached { SSHProcess.stopAllForQuit() }.value
    }
}
#endif
