import Foundation
import XCTest
@testable import GlucyScope

final class HybridRecoveryTests: XCTestCase {
    func testNominatedICEWithOnlyOneWayStartIsReplaced() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var servers = IceServers(stun: nil, turn: nil)
        servers.loopbackOnly = true
        let fixture = QueuedIcePeer(servers: servers)
        let peer = fixture.agent
        defer { fixture.queue.sync { peer.close() } }
        let gathered = expectation(description: "phone fixture gathered")
        let acked = expectation(description: "phone fixture acknowledged Scope START but never sent its own")
        acked.assertForOverFulfill = false
        fixture.queue.sync {
            peer.onGatheringDone = { gathered.fulfill() }
            peer.onData = { bytes in
                guard var header = UDPHeader(bytes), header.command == .start, !header.ack else { return }
                header.ack = true
                _ = peer.send(header.bytes)
                acked.fulfill()
            }
            peer.gather()
        }
        await fulfillment(of: [gathered], timeout: 3)
        let offer = fixture.queue.sync { peer.localDescription() }
        XCTAssertTrue(offer.contains("candidate:"), offer)
        let pairing = MirrorPairing(kind: .hybrid, name: "test", label: "Scope test", password: "fixture-password")
        var settings = HybridNetworkSettings()
        settings.useLocalDiscovery = false
        settings.rendezvousHost = "fixture.test"
        let replaced = expectation(description: "Scope replaces nominated generation that cannot carry data")
        replaced.assertForOverFulfill = false
        let generations = expectation(description: "Scope started an initial and a replacement generation")
        generations.expectedFulfillmentCount = 2
        let connection = HybridMirrorConnection(pairing: pairing, settings: settings,
            store: MirrorFileStore(root: root), status: { status in
                if status == .failed("mirror START timed out") { replaced.fulfill() }
                if status == .waitingForPhone { generations.fulfill() }
            }, events: { _ in XCTFail("No session without bidirectional START") },
            rendezvousRequest: { _, method, path, body in
                switch (method, path) {
                case ("GET", "/description"):
                    return .init(status: 200, body: [0, 0, 0, 0] + Array(offer.utf8) + [0])
                case ("PUT", "/description"), ("PUT", "/address"):
                    let payload = String(decoding: body.dropFirst(9).drop(while: { $0 != 0 }).dropFirst().prefix(while: { $0 != 0 }), as: UTF8.self)
                    fixture.queue.async {
                        if path == "/description" { _ = fixture.agent.setRemoteDescription(payload) }
                        else { fixture.agent.addRemoteCandidate(payload) }
                    }
                    return .init(status: 200, body: [])
                case ("GET", "/address"), ("PUT", "/failure"):
                    return .init(status: 200, body: [])
                default:
                    return .init(status: 400, body: [])
                }
            }, negotiationTimeout: .seconds(3), iceServersOverride: servers)
        connection.start()
        defer { connection.stop() }
        await fulfillment(of: [acked, replaced, generations], timeout: 6, enforceOrder: true)
    }
}

// The fixture only touches IceAgent state on its serial queue.
private final class QueuedIcePeer: @unchecked Sendable {
    let queue = DispatchQueue(label: "hybrid-recovery-fixture")
    let agent: IceAgent

    init(servers: IceServers) { agent = IceAgent(queue: queue, servers: servers) }
}
