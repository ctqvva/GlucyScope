import XCTest
@testable import GlucyScope

/// Vectors produced by JugglucoNG's patched LibAscon (Common/src/main/cpp/LibAscon),
/// replaying a mirror-style conversation on two long-lived contexts.
final class AsconTests: XCTestCase {
    private let key: [UInt8] = (0..<16).map { UInt8(($0 * 7 + 3) & 0xFF) }
    private let nonce: [UInt8] = (0..<16).map { UInt8(0xA0 + $0) }

    func testOneShotMatchesLibAscon() {
        let ad: [UInt8] = (0..<11).map { UInt8($0) }
        let pt: [UInt8] = (0..<37).map { UInt8(($0 * 3) & 0xFF) }
        let (ct, tag) = Ascon128a.seal(key: key, nonce: nonce, associatedData: ad, plaintext: pt)
        XCTAssertEqual(ct.hex, "09e68d5fcecd427e019d43bbf301b9cff00c506bf53becce320d031a7a4fa54819c4a78850")
        XCTAssertEqual(tag.hex, "a6e79a1a7872ea1b75a08daa312b2cc4")
        XCTAssertEqual(Ascon128a.open(key: key, nonce: nonce, associatedData: ad, ciphertext: ct, tag: tag), pt)
        var bad = tag
        bad[0] ^= 1
        XCTAssertNil(Ascon128a.open(key: key, nonce: nonce, associatedData: ad, ciphertext: ct, tag: bad))
    }

    func testChainedConversationMatchesLibAscon() {
        var sender = Ascon128a(key: key, nonce: nonce)
        var receiver = Ascon128a(key: key, nonce: nonce)

        // m1: sender, two updates
        let m1: [UInt8] = (0..<24).map { UInt8(0x10 + $0) }
        var ct = sender.encryptUpdate(Array(m1[0..<4]))
        ct += sender.encryptUpdate(Array(m1[4...]))
        var fin = sender.encryptFinal()
        ct += fin.ciphertext
        XCTAssertEqual(ct.hex, "cc2653ab879590fbf2c3a973a554fa48260fc88097d57325")
        XCTAssertEqual(fin.tag.hex, "b63b909a5907c1ce945d9142d3a16281")
        var pt = receiver.decryptUpdate(Array(ct[0..<16]))
        pt += receiver.decryptUpdate(Array(ct[16...]))
        var dec = receiver.decryptFinal(expectedTag: fin.tag)
        pt += dec.plaintext
        XCTAssertTrue(dec.valid)
        XCTAssertEqual(pt, m1)

        // reply: receiver encrypts on the same context (direction switch)
        let rep: [UInt8] = [3, 0, 0xFC, 0xFF]
        ct = receiver.encryptUpdate(rep)
        fin = receiver.encryptFinal()
        ct += fin.ciphertext
        XCTAssertEqual(ct.hex, "21260855")
        XCTAssertEqual(fin.tag.hex, "f853716fc84a1dbe092d3f8e30dcf4f9")
        _ = sender.decryptUpdate(ct)
        XCTAssertTrue(sender.decryptFinal(expectedTag: fin.tag).valid)

        // m2: sender, single update; receiver decrypts 16 + rest
        let m2: [UInt8] = (0..<100).map { UInt8(255 - $0) }
        ct = sender.encryptUpdate(m2)
        fin = sender.encryptFinal()
        ct += fin.ciphertext
        XCTAssertEqual(ct.hex, "086087216b19b7053fb9a23817be120345ae131538fc0ac6d64b0db4447f09cdd2fa49694dcee9e85e19b69f14ce4235c626fe921c14227049a841efd9b738dd78cdc378cb5cb09d463d0f4bd9a889233e51c9a609a21f42ff51eb1439f0b97baf7410d6")
        XCTAssertEqual(fin.tag.hex, "f1be3ee9c5ce0e97fbc054f41c831e21")
        pt = receiver.decryptUpdate(Array(ct[0..<16]))
        pt += receiver.decryptUpdate(Array(ct[16...]))
        dec = receiver.decryptFinal(expectedTag: fin.tag)
        pt += dec.plaintext
        XCTAssertTrue(dec.valid)
        XCTAssertEqual(pt, m2)

        // m3: sender again (no direction switch)
        ct = sender.encryptUpdate([1, 2, 3, 4, 5, 6, 7])
        fin = sender.encryptFinal()
        ct += fin.ciphertext
        XCTAssertEqual(ct.hex, "f9936336d76ca8")
        XCTAssertEqual(fin.tag.hex, "66a99e8ee783d019ce47cf5d421efebf")
    }
}
