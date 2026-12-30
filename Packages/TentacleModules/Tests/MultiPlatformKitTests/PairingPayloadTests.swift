import Foundation
import Testing
import ConnectAPI
import MultiPlatformKit

struct PairingPayloadTests {
    private let pin = String(repeating: "ab", count: 32)

    @Test func roundTripsCompactPairingURI() throws {
        let connection = HostConnection(
            hostId: "host-123",
            baseURL: URL(string: "https://mac.local:8443")!,
            token: "secret-token-value",
            certificateSHA256: pin,
            displayName: "Studio Mac"
        )
        let encoded = try PairingPayload.encode(
            connection,
            alternateAddresses: ["https://192.168.1.101:8443", "https://localhost:8443"]
        )
        #expect(encoded.hasPrefix("tentacle://pair?"))
        let decoded = try PairingPayload.decode(encoded)
        #expect(decoded.address == "https://mac.local:8443")
        #expect(decoded.alternateAddresses == ["https://192.168.1.101:8443"])
        #expect(decoded.allCandidateAddresses == ["https://mac.local:8443", "https://192.168.1.101:8443"])
        #expect(decoded.token == "secret-token-value")
        #expect(decoded.fingerprint == pin)
        #expect(decoded.hostId == "host-123")
        #expect(decoded.displayName == "Studio Mac")
        let direct = try decoded.directAddress()
        #expect(direct.url.absoluteString == "https://mac.local:8443")
        #expect(direct.fingerprint == pin)
    }

    @Test func decodesLegacyPairingJSON() throws {
        let json = """
        {"hostId":"h1","baseURL":"https://192.168.1.10:8443","token":"tok123","certificateSHA256":"\(pin.uppercased())","displayName":"My Mac"}
        """
        let decoded = try PairingPayload.decode(json)
        #expect(decoded.address == "https://192.168.1.10:8443")
        #expect(decoded.token == "tok123")
        #expect(decoded.fingerprint == pin)
        #expect(decoded.hostId == "h1")
        #expect(decoded.displayName == "My Mac")
    }

    @Test(arguments: [
        "",
        "https://example.com/pair?url=https://mac.local:8443&token=t&pin=\(String(repeating: "a", count: 64))",
        "tentacle://pair?url=http://mac.local:8443&token=t&pin=\(String(repeating: "a", count: 64))",
        "tentacle://pair?url=https://mac.local:8443&token=&pin=\(String(repeating: "a", count: 64))",
        "tentacle://pair?url=https://mac.local:8443&token=t&pin=short",
    ])
    func rejectsMalformedPayloads(_ raw: String) {
        #expect(throws: (any Error).self) { try PairingPayload.decode(raw) }
    }
}

struct TerminalInputHelperTests {
    @Test func sanitizesPastedTextAndNormalizesLineEndings() {
        let raw = "echo hello\r\nls -la\n\u{0007}\u{001b}[31mtest\t1\u{007f}"
        let encoded = String(decoding: TerminalInputEncoder.encodePaste(raw), as: UTF8.self)
        #expect(encoded == "echo hello\rls -la\r  [31mtest\t1 ")
    }

    @Test func encodesModifiedArrowKeys() {
        #expect(String(decoding: TerminalInputEncoder.encodeArrow(.up), as: UTF8.self) == "\u{1b}[A")
        #expect(String(decoding: TerminalInputEncoder.encodeArrow(.left, control: true), as: UTF8.self) == "\u{1b}[1;5D")
        #expect(String(decoding: TerminalInputEncoder.encodeArrow(.right, meta: true), as: UTF8.self) == "\u{1b}[1;3C")
        #expect(String(decoding: TerminalInputEncoder.encodeArrow(.down, control: true, meta: true), as: UTF8.self) == "\u{1b}[1;7B")
    }

    @Test func clampsAndStepsFontSizes() {
        #expect(TerminalFontPreferences.clamp(4) == TerminalFontPreferences.minSize)
        #expect(TerminalFontPreferences.clamp(6) == TerminalFontPreferences.minSize)
        #expect(TerminalFontPreferences.clamp(30) == TerminalFontPreferences.maxSize)
        #expect(TerminalFontPreferences.stepped(from: 12, delta: 1) == 13)
        #expect(TerminalFontPreferences.stepped(from: TerminalFontPreferences.minSize, delta: -1) == TerminalFontPreferences.minSize)
    }

    @Test func mobileTerminalLayoutFitsScreenStrictlyWhenPreferMobileFitIsEnabled() {
        // Before connect (remoteCols == nil) or once remote tmux fits portrait iPhone (382pt / 7.2pt = 53 cols),
        // canvas width equals viewport width with zero horizontal scrolling.
        let initialCols = MobileTerminalLayout.targetColumns(
            viewportWidth: 382,
            cellWidth: 7.2,
            remoteCols: nil,
            desktopAttached: false,
            preferMobileFit: true
        )
        #expect(initialCols == 53)
        #expect(MobileTerminalLayout.canvasWidth(viewportWidth: 382, cellWidth: 7.2, targetColumns: initialCols) == 382)

        let fittedRemoteCols = MobileTerminalLayout.targetColumns(
            viewportWidth: 382,
            cellWidth: 7.2,
            remoteCols: 53,
            desktopAttached: true,
            preferMobileFit: true
        )
        #expect(fittedRemoteCols == 53)
        #expect(MobileTerminalLayout.canvasWidth(viewportWidth: 382, cellWidth: 7.2, targetColumns: fittedRemoteCols) == 382)

        // When preferMobileFit is enabled, even if the remote pane currently reports wider columns,
        // keep the outer mobile terminal fitted strictly to the screen with zero outer horizontal scroll.
        // Wide diff content is presented in dedicated horizontally-scrollable diff containers instead.
        let widerRemoteCols = MobileTerminalLayout.targetColumns(
            viewportWidth: 382,
            cellWidth: 7.2,
            remoteCols: 140,
            desktopAttached: true,
            preferMobileFit: true
        )
        #expect(widerRemoteCols == 53)
        #expect(MobileTerminalLayout.canvasWidth(viewportWidth: 382, cellWidth: 7.2, targetColumns: widerRemoteCols) == 382)

        // Degenerate narrow viewport clamps to the safety floor.
        let tinyCols = MobileTerminalLayout.targetColumns(
            viewportWidth: 60,
            cellWidth: 7.2,
            remoteCols: nil,
            desktopAttached: false,
            preferMobileFit: true
        )
        #expect(tinyCols == MobileTerminalLayout.minimumColumns)

        // When desktop is attached and user explicitly opts out of mobile fit, mirror desktop width.
        let mirroredCols = MobileTerminalLayout.targetColumns(
            viewportWidth: 382,
            cellWidth: 7.2,
            remoteCols: 140,
            desktopAttached: true,
            preferMobileFit: false
        )
        #expect(mirroredCols == 140)
        #expect(MobileTerminalLayout.canvasWidth(viewportWidth: 382, cellWidth: 7.2, targetColumns: mirroredCols) > 382)

        // Landscape / iPad uses full available columns with no unnecessary horizontal scroll.
        let landscapeCols = MobileTerminalLayout.targetColumns(
            viewportWidth: 800,
            cellWidth: 7.2,
            remoteCols: 80,
            desktopAttached: false,
            preferMobileFit: true
        )
        #expect(landscapeCols == 111)
        #expect(MobileTerminalLayout.canvasWidth(viewportWidth: 800, cellWidth: 7.2, targetColumns: landscapeCols) == 800)

        // Fit-width font calculation scales 80 cols into 382pt (~7.5pt) within allowed font bounds.
        let fitted = MobileTerminalLayout.fitFontSize(
            viewportWidth: 382,
            targetColumns: 80,
            referenceCellWidth: 7.2,
            referenceFontSize: 12
        )
        #expect(fitted >= TerminalFontPreferences.minSize)
        #expect(fitted <= 8.0)
    }
}
