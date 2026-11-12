import XCTest
@testable import GlucyScope

final class IceDescriptionTests: XCTestCase {
    func testLANReplacementDetectionUsesWireCredentials() {
        let original = "a=ice-ufrag:phone\r\na=ice-pwd:password\r\n"
        let replacement = "a=ice-ufrag:replacement\r\na=ice-pwd:new-password\r\n"
        XCTAssertEqual(LocalIceSignal.credentials(original), ["phone", "password"])
        XCTAssertEqual(LocalIceSignal.credentials(original.replacingOccurrences(of: "\r\n", with: "\n")),
                       LocalIceSignal.credentials(original))
        XCTAssertNotEqual(LocalIceSignal.credentials(original), LocalIceSignal.credentials(replacement))
        XCTAssertNil(LocalIceSignal.credentials("a=ice-ufrag:incomplete\r\n"))
    }

    func testAcceptsPhoneCRLFDescription() {
        let queue = DispatchQueue(label: "test.ice-description")
        let agent = IceAgent(queue: queue, servers: IceServers(stun: nil, turn: nil))
        queue.sync {
            // libjuice sends CRLF. Swift treats CRLF as one Character.
            XCTAssertTrue(agent.setRemoteDescription("a=ice-ufrag:phone\r\na=ice-pwd:phone-password\r\na=ice-options:ice2,trickle\r\n"))
            XCTAssertTrue(agent.setRemoteDescription("a=ice-ufrag:phone\na=ice-pwd:phone-password\n"))
            XCTAssertFalse(agent.setRemoteDescription("a=ice-ufrag:replacement\r\na=ice-pwd:new-password\r\n"))
            agent.close()
        }
    }

    func testAcceptsOurOwnWireDescription() {
        let queue = DispatchQueue(label: "test.ice-roundtrip")
        let offerer = IceAgent(queue: queue, servers: IceServers(stun: nil, turn: nil))
        let answerer = IceAgent(queue: queue, servers: IceServers(stun: nil, turn: nil))
        queue.sync {
            XCTAssertTrue(answerer.setRemoteDescription(offerer.localDescription()))
            offerer.close()
            answerer.close()
        }
    }
}
