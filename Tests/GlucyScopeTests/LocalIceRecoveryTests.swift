import Foundation
import XCTest
@testable import GlucyScope

final class LocalIceRecoveryTests: XCTestCase {
    func testAuthenticatedLANDuplicateCannotSupersedeRendezvousOfferButNewCredentialsCan() {
        let signal = Fixture()
        var restarts = 0
        var attemptedLANOffers = 0
        var candidates: [String] = []
        signal.receiver.setAcceptedRemoteDescription(signal.originalOffer)
        signal.receiver.onPeerGenerationChanged = { restarts += 1 }
        signal.receiver.onDescription = { _ in attemptedLANOffers += 1; return false }
        signal.receiver.onCandidate = { candidates.append($0) }

        signal.deliver(.hello, from: signal.oldToken)
        signal.deliver(.hello, from: signal.newToken)
        signal.deliver(.candidate, from: signal.newToken, data: "LAN candidate")
        signal.deliver(.description, from: signal.newToken, data: signal.originalOffer)
        XCTAssertEqual(restarts, 0)
        XCTAssertEqual(attemptedLANOffers, 1)
        XCTAssertTrue(candidates.isEmpty, "A public offer cannot start consuming LAN trickle.")

        signal.deliver(.description, from: signal.newToken, data: signal.newOffer, confirmed: false)
        XCTAssertEqual(restarts, 0, "A replacement must echo this receiver's current token.")
        signal.deliver(.description, from: signal.newToken, data: signal.newOffer)
        XCTAssertEqual(restarts, 1)
        XCTAssertTrue(candidates.isEmpty)
    }

    func testReplacementTokenClearsPendingTrickleBeforeFirstOffer() {
        let signal = Fixture()
        var restarts = 0
        var candidates: [String] = []
        var done = 0
        signal.receiver.onPeerGenerationChanged = { restarts += 1 }
        signal.receiver.onDescription = { _ in true }
        signal.receiver.onCandidate = { candidates.append($0) }
        signal.receiver.onGatheringDone = { done += 1 }

        signal.deliver(.candidate, from: signal.oldToken, data: "stale")
        signal.deliver(.gatheringDone, from: signal.oldToken)
        signal.deliver(.candidate, from: signal.newToken, data: "current")
        signal.deliver(.description, from: signal.newToken, data: signal.newOffer)
        XCTAssertEqual(restarts, 0)
        XCTAssertEqual(candidates, ["current"])
        XCTAssertEqual(done, 0)
    }
}

private final class Fixture {
    let receiver: LocalIceSignal
    let originalOffer = "a=ice-ufrag:original\r\na=ice-pwd:original-password\r\n"
    let newOffer = "a=ice-ufrag:replacement\r\na=ice-pwd:replacement-password\r\n"
    let oldToken = String(repeating: "b", count: 32)
    let newToken = String(repeating: "c", count: 32)

    init() {
        receiver = LocalIceSignal(label: "fixture", side: true, key: Array(repeating: 3, count: 16),
                                  generation: String(repeating: "a", count: 32), queue: DispatchQueue(label: "fixture"))
    }

    func deliver(_ type: LocalIceSignal.MessageType, from token: String,
                 data: String = "", confirmed: Bool = true) {
        let label = Array(receiver.label.utf8), body = Array(data.utf8)
        var plain: [UInt8] = [type.rawValue, 0]
        plain += StunMessage.be16(UInt16(label.count)) + StunMessage.be16(UInt16(body.count))
        plain += Array(token.utf8)
        plain += confirmed ? Array(receiver.generation.utf8) : Array(repeating: 0, count: 32)
        plain += label + body
        let nonce = MirrorWire.randomBytes(16)
        let header = Array("JNGI".utf8) + [1, 0] + nonce + StunMessage.be16(UInt16(plain.count))
        let (ciphertext, tag) = Ascon128a.seal(key: receiver.key, nonce: nonce, associatedData: header, plaintext: plain)
        receiver.handle(header + ciphertext + tag)
    }
}
