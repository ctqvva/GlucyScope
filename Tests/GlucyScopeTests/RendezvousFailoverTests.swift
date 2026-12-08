import XCTest
@testable import GlucyScope

final class RendezvousFailoverTests: XCTestCase {
    func testMatchesAndroidEndpointsAndKeepsCustomHostExclusive() {
        let expected = ["azure.juggluco.nl", "ipv6.juggluco.nl"]
        XCTAssertEqual(MirrorPairing.rendezvousHosts(for: "abc", customHost: ""), expected)
        XCTAssertEqual(MirrorPairing.rendezvousHosts(for: "abc", customHost: "example.test"), ["example.test"])
        for label in ["a", "b", "c", "d"] {
            let bundled = MirrorPairing.defaultRendezvousHosts
            let primary = MirrorPairing.defaultRendezvousHost(for: label)
            let index = bundled.firstIndex(of: primary)!
            XCTAssertEqual(MirrorPairing.rendezvousHosts(for: label, customHost: ""),
                           [primary, bundled[(index + 1) % bundled.count]])
        }
    }

    func testLatePrimaryOfferCannotSplitAnswerAndCandidatesAcrossServers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var pairing = MirrorPairing(kind: .hybrid, name: "test", label: "Scope test", password: "fixture-password")
        pairing.iceLabel = "abc"
        var settings = HybridNetworkSettings()
        settings.useLocalDiscovery = false
        settings.stunHost = ""
        let primary = "azure.juggluco.nl", alternate = "ipv6.juggluco.nl"
        let primarySeen = expectation(description: "hash-selected server polled")
        let answer = expectation(description: "answer sent")
        let address = expectation(description: "candidate stream opened")
        primarySeen.assertForOverFulfill = false
        answer.assertForOverFulfill = false
        address.assertForOverFulfill = false
        let sent = Calls()
        let connection = HybridMirrorConnection(pairing: pairing, settings: settings,
            store: MirrorFileStore(root: root), status: { _ in }, events: { _ in },
            rendezvousRequest: { host, method, path, _ in
                await sent.add("\(host) \(method) \(path)")
                switch (method, path) {
                case ("GET", "/description"):
                    if host == primary {
                        primarySeen.fulfill()
                        try? await Task.sleep(for: .milliseconds(500))
                    }
                    let name = host == primary ? "late" : "alternate"
                    let sdp = "a=ice-ufrag:\(name)\r\na=ice-pwd:fixture-password-for-offer\r\n"
                    return .init(status: 200, body: [0, 0, 0, 0] + Array(sdp.utf8) + [0])
                case ("PUT", "/description"):
                    answer.fulfill()
                    return .init(status: 200, body: [])
                case ("GET", "/address"):
                    address.fulfill()
                    return .init(status: 200, body: [])
                case ("PUT", "/address"):
                    return .init(status: 200, body: [])
                default:
                    return .init(status: 400, body: [])
                }
            }, fallbackDelay: .milliseconds(30))
        connection.start()
        defer { connection.stop() }
        await fulfillment(of: [primarySeen, answer, address], timeout: 3)
        // Let the already-issued primary request actually return an offer.
        try await Task.sleep(for: .milliseconds(550))
        let requests = await sent.values
        XCTAssertTrue(requests.contains("\(alternate) GET /description"))
        XCTAssertTrue(requests.contains("\(alternate) PUT /description"))
        XCTAssertTrue(requests.contains("\(alternate) GET /address"))
        XCTAssertFalse(requests.contains("\(primary) PUT /description"))
        XCTAssertFalse(requests.contains("\(primary) GET /address"))
        XCTAssertFalse(requests.contains("\(primary) PUT /address"))
    }
}

private actor Calls {
    private(set) var values = [String]()
    func add(_ value: String) { values.append(value) }
}
