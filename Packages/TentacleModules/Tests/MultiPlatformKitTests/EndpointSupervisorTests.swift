import XCTest
@testable import ConnectAPI

final class EndpointSupervisorTests: XCTestCase {
    func testOrderedCandidatesPlacesDirectBeforeTailscaleAndDeduplicates() {
        let ts = URL(string: "https://100.80.1.2:8443")!
        let lan = URL(string: "https://192.168.1.50:8443")!
        let bonjour = URL(string: "https://mac.local:8443")!

        let ordered = EndpointSupervisor.orderedCandidates(
            primary: ts,
            alternates: [lan, ts, bonjour, lan]
        )
        XCTAssertEqual(ordered, [lan, bonjour, ts])
    }

    func testRacePrefersDirectOverSlightlyFasterTailscale() async {
        let ts = URL(string: "https://100.80.1.2:8443")!
        let lan = URL(string: "https://192.168.1.50:8443")!

        let winner = await EndpointSupervisor.raceEndpoints(
            [ts, lan],
            directPreferenceWindowNanos: 120_000_000
        ) { url in
            if url == lan {
                try? await Task.sleep(nanoseconds: 25_000_000)
                return true
            }
            return true
        }
        XCTAssertEqual(winner, lan)
    }

    func testRaceFallsBackToTailscaleWhenDirectFails() async {
        let ts = URL(string: "https://100.80.1.2:8443")!
        let lan = URL(string: "https://192.168.1.50:8443")!

        let winner = await EndpointSupervisor.raceEndpoints(
            [lan, ts],
            directPreferenceWindowNanos: 30_000_000
        ) { url in
            url == ts
        }
        XCTAssertEqual(winner, ts)
    }

    func testDirectReturnCandidateOnlyWhenOnWiFiAndIntervalElapsed() {
        let ts = URL(string: "https://100.80.1.2:8443")!
        let lan = URL(string: "https://192.168.1.50:8443")!
        let now = Date()

        XCTAssertNil(EndpointSupervisor.directReturnCandidate(
            activeURL: ts, alternates: [lan], isOnWiFi: false, lastProbeAt: nil, now: now
        ))
        XCTAssertEqual(EndpointSupervisor.directReturnCandidate(
            activeURL: ts, alternates: [lan], isOnWiFi: true, lastProbeAt: nil, now: now
        ), lan)
        XCTAssertNil(EndpointSupervisor.directReturnCandidate(
            activeURL: ts, alternates: [lan], isOnWiFi: true,
            lastProbeAt: now.addingTimeInterval(-10), now: now
        ))
        XCTAssertEqual(EndpointSupervisor.directReturnCandidate(
            activeURL: ts, alternates: [lan], isOnWiFi: true,
            lastProbeAt: now.addingTimeInterval(-60), now: now
        ), lan)
    }

    func testHostConnectionCodableBackwardCompatibleWithoutAlternateEndpoints() throws {
        let legacyJSON = #"{"hostId":"h1","baseURL":"https://100.80.1.2:8443","token":"tok"}"#
        let decoded = try JSONDecoder().decode(HostConnection.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.hostId, "h1")
        XCTAssertNil(decoded.alternateEndpoints)

        let lan = URL(string: "https://192.168.1.50:8443")!
        let switched = decoded.withPreferredBaseURL(lan)
        XCTAssertEqual(switched.baseURL, lan)
        XCTAssertEqual(switched.alternateEndpoints, [URL(string: "https://100.80.1.2:8443")!])
    }
}
