#if os(macOS)
import Foundation
import CryptoKit
import XCTest
@testable import ConnectAPI
@testable import TerminalAPI
@testable import MultiPlatformKit
@testable import TerminalUI

/// End-to-end cross-language integration test exercising the real Swift
/// `TerminalTransport` / `TerminalModel` / `TerminalSurface` against a live
/// Go `tentacle-host` + `tentacle-pty-host` daemon over HTTPS/WSS (zero tmux).
@MainActor
final class LiveHostBinaryE2ETests: XCTestCase {
    private struct PairPayload: Decodable {
        let hostId: String
        let baseURL: String
        let token: String
        let certificateSHA256: String
    }

    private func resolveHostBinaries() throws -> (host: URL, ptyHost: URL) {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // MultiPlatformKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // TentacleModules
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // repo root
        let binDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tentacle-e2e-bins-\(ProcessInfo.processInfo.processIdentifier)")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)

        let hostBin: URL
        if let env = ProcessInfo.processInfo.environment["TENTACLE_E2E_HOST_BIN"],
           FileManager.default.isExecutableFile(atPath: env) {
            hostBin = URL(fileURLWithPath: env)
        } else {
            hostBin = binDir.appendingPathComponent("tentacle-host")
            if !FileManager.default.isExecutableFile(atPath: hostBin.path) {
                try buildGoBinary(sourceDir: repoRoot.appendingPathComponent("Services/Host"), output: hostBin)
            }
        }

        let ptyHostBin: URL
        if let env = ProcessInfo.processInfo.environment["TENTACLE_E2E_PTY_HOST_BIN"],
           FileManager.default.isExecutableFile(atPath: env) {
            ptyHostBin = URL(fileURLWithPath: env)
        } else {
            ptyHostBin = binDir.appendingPathComponent("tentacle-pty-host")
            if !FileManager.default.isExecutableFile(atPath: ptyHostBin.path) {
                try buildGoBinary(sourceDir: repoRoot.appendingPathComponent("Services/PtyHost"), output: ptyHostBin)
            }
        }
        return (hostBin, ptyHostBin)
    }

    private func buildGoBinary(sourceDir: URL, output: URL) throws {
        let build = Process()
        build.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        build.arguments = ["go", "build", "-o", output.path, "."]
        build.currentDirectoryURL = sourceDir
        var env = ProcessInfo.processInfo.environment
        env["CGO_ENABLED"] = "0"
        build.environment = env
        try build.run()
        build.waitUntilExit()
        guard build.terminationStatus == 0 else {
            throw NSError(domain: "LiveHostBinaryE2ETests", code: Int(build.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "go build failed in \(sourceDir.path)"])
        }
    }

    private func freeLocalPort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "LiveHostBinaryE2ETests", code: 1) }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { throw NSError(domain: "LiveHostBinaryE2ETests", code: 2) }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard got == 0 else { throw NSError(domain: "LiveHostBinaryE2ETests", code: 3) }
        return Int(UInt16(bigEndian: addr.sin_port))
    }

    private func waitUntil(timeout: TimeInterval = 10, _ predicate: @escaping @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return predicate()
    }

    func testSwiftClientAgainstLiveGoHostBinaryZlibDualDeviceAndAlerts() async throws {
        let (hostBin, ptyHostBin) = try resolveHostBinaries()
        let port = try freeLocalPort()
        let stateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tentacle-e2e-state-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)

        let serve = Process()
        serve.executableURL = hostBin
        serve.arguments = [
            "serve",
            "--state-dir", stateDir.path,
            "--listen", "127.0.0.1:\(port)",
            "--pty-host", ptyHostBin.path,
            "--shell", "/bin/sh",
        ]
        serve.standardOutput = FileHandle.nullDevice
        serve.standardError = FileHandle.nullDevice
        try serve.run()

        defer {
            let quit = Process()
            quit.executableURL = hostBin
            quit.arguments = ["quit", "--state-dir", stateDir.path]
            quit.standardOutput = FileHandle.nullDevice
            quit.standardError = FileHandle.nullDevice
            try? quit.run()
            quit.waitUntilExit()
            if serve.isRunning {
                serve.terminate()
                serve.waitUntilExit()
            }
            try? FileManager.default.removeItem(at: stateDir)
        }

        // Wait for runtime.json to appear.
        let runtimeFile = stateDir.appendingPathComponent("runtime.json")
        let runtimeReady = await waitUntil(timeout: 10) {
            FileManager.default.fileExists(atPath: runtimeFile.path)
        }
        XCTAssertTrue(runtimeReady, "tentacle-host did not publish runtime.json")

        // Pair via CLI to obtain real TLS pin + bearer token.
        let pairPipe = Pipe()
        let pairProc = Process()
        pairProc.executableURL = hostBin
        pairProc.arguments = [
            "pair",
            "--state-dir", stateDir.path,
            "--base-url", "https://127.0.0.1:\(port)",
        ]
        pairProc.standardOutput = pairPipe
        try pairProc.run()
        pairProc.waitUntilExit()
        XCTAssertEqual(pairProc.terminationStatus, 0)
        let pairData = pairPipe.fileHandleForReading.readDataToEndOfFile()
        let pair = try JSONDecoder().decode(PairPayload.self, from: pairData)

        let connection = HostConnection(
            hostId: pair.hostId,
            baseURL: URL(string: pair.baseURL)!,
            token: pair.token,
            certificateSHA256: pair.certificateSHA256,
            displayName: "E2E Mac"
        )
        let client = HostClient(connection: connection)
        let session = try await client.create(
            title: "E2E Shell",
            cwd: stateDir.path,
            script: ""
        )

        // 1. Connect real macOS TerminalModel + TerminalSurface (negotiates binary=1 & flow=1).
        let macModel = TerminalModel(
            connection: connection,
            sessionID: session.id,
            automaticallyAcquireInput: true,
            supportsTerminalReplies: true
        )
        let surface = TerminalSurface(model: macModel)
        var capturedOutput = ""
        let existingOutputHandler = macModel.output
        macModel.output = { (data: Data) in
            capturedOutput += String(decoding: data, as: UTF8.self)
            existingOutputHandler?(data)
        }
        var receivedAlerts: [(kind: String, title: String?, body: String?)] = []
        macModel.onSessionAlert = { kind, title, body in
            receivedAlerts.append((kind, title, body))
        }

        macModel.resize(cols: 120, rows: 36)
        macModel.connect()
        let macConnected = await waitUntil(timeout: 8) { macModel.isConnected && macModel.isWriter }
        XCTAssertTrue(macConnected, "macOS TerminalModel failed to connect/acquire writer: \(macModel.statusKind)")
        XCTAssertTrue(macModel.flowControlNegotiated, "Expected flow=1 negotiation with live Go Host")

        // 2. Send binary input -> Go tentacle-pty-host -> small uncompressed + large zlib-compressed output!
        macModel.input(Data("echo SWIFT_GO_BIN_OK\n".utf8))
        let sawSmall = await waitUntil(timeout: 6) { capturedOutput.contains("SWIFT_GO_BIN_OK") }
        XCTAssertTrue(sawSmall, "Missing small binary output; got: \(capturedOutput.suffix(300))")

        // Emit > 8 KiB repetitive text so Go compress/zlib triggers flagZlib=0x01 and Swift Compression decodes it!
        macModel.input(Data("seq -f 'ZLIB_CROSS_LANG_%04g_PADDING_ABCDEFGH' 1 260; echo ZLIB_END_OK\n".utf8))
        let sawZlib = await waitUntil(timeout: 8) {
            capturedOutput.contains("ZLIB_CROSS_LANG_0260_PADDING_ABCDEFGH")
                && capturedOutput.contains("ZLIB_END_OK")
        }
        XCTAssertTrue(sawZlib, "Cross-language Go zlib -> Swift Compression decode failed!")

        // 3. Emit raw OSC 9 notification directly (no tmux DCS passthrough!) and verify Swift receives session.alert!
        macModel.input(Data("printf '\\033]9;SwiftGoAlertOK\\007'\n".utf8))
        let sawAlert = await waitUntil(timeout: 6) {
            receivedAlerts.contains { $0.kind == "notification" && $0.body == "SwiftGoAlertOK" }
        }
        XCTAssertTrue(sawAlert, "Expected OSC 9 session.alert; received: \(receivedAlerts)")

        // 4. Dual-device collaboration: iPhone joins with fit=1 (48x30) -> Mac parks!
        let iosTransport = try await TerminalTransport(
            client: client,
            sessionId: session.id,
            clientId: "e2e-iphone",
            device: "ios",
            deviceName: "iPhone",
            cols: 48,
            rows: 30,
            fit: true,
            intent: "user",
            binary: true,
            flow: true
        )
        let iosReady = try await iosTransport.receive(timeout: .seconds(5))
        XCTAssertEqual(iosReady.type, "ready")
        XCTAssertEqual(iosReady.binary, true)
        XCTAssertEqual(iosReady.cols, 48)
        XCTAssertEqual(iosReady.rows, 30)
        XCTAssertEqual(iosReady.layoutDriver, "mobile")

        let macParked = await waitUntil(timeout: 6) {
            macModel.isParkedForMobile && macModel.remoteSize?.cols == 48 && macModel.remoteSize?.rows == 30
        }
        XCTAssertTrue(macParked, "Expected macOS model to park for iPhone; driver=\(macModel.layoutDriver) size=\(String(describing: macModel.remoteSize))")

        // Apply Grid Parking on real SwiftTerm TerminalSurface and verify SwiftTerm logical dimensions parked at 48x30!
        surface.updateDesktopGridParking(driver: macModel.layoutDriver, remoteSize: macModel.remoteSize)
        XCTAssertEqual(surface.terminal.terminalDimensions.cols, 48)
        XCTAssertEqual(surface.terminal.terminalDimensions.rows, 30)

        // Mac clicks Restore -> enters desktopRestoreHold and restores 120x36!
        macModel.reportDesktopBaseline(cols: 120, rows: 36)
        macModel.reclaimViewport()
        let macRestored = await waitUntil(timeout: 6) {
            macModel.layoutDriver == TerminalLayoutDriver.desktopRestoreHold && macModel.remoteSize?.cols == 120
        }
        XCTAssertTrue(macRestored, "Expected macOS reclaim to enter desktopRestoreHold at 120; got \(macModel.layoutDriver) \(String(describing: macModel.remoteSize))")

        // Passive iPhone reconnect (intent=reconnect) MUST NOT shrink Mac back to 48!
        let iosReconnect = try await TerminalTransport(
            client: client,
            sessionId: session.id,
            clientId: "e2e-iphone-2",
            device: "ios",
            deviceName: "iPhone",
            cols: 48,
            rows: 30,
            fit: true,
            intent: "reconnect",
            binary: true,
            flow: true
        )
        let iosReconnectReady = try await iosReconnect.receive(timeout: .seconds(5))
        XCTAssertEqual(iosReconnectReady.cols, 120, "Passive mobile reconnect must not steal desktop-restore-hold")

        iosTransport.close()
        iosReconnect.close()
        macModel.disconnect()
        surface.close()
    }
}
#endif
