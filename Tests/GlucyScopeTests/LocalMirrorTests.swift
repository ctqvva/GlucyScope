import XCTest
@testable import GlucyScope

final class LocalMirrorTests: XCTestCase {
    func testStopClosesSocketWaitingForHandshake() async throws {
        let (phone, mac) = PipeEnd.pair()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var pairing = MirrorPairing(kind: .local, name: "test", label: "Local Clone", password: "")
        pairing.hosts = ["test"]
        let connection = LocalMirrorConnection(pairing: pairing, store: MirrorFileStore(root: root),
            status: { _ in }, events: { _ in }, connect: { _, _ in mac })
        connection.start()
        _ = try await phone.readExactly(16 + 14)
        connection.stop()
        let closed = expectation(description: "pending handshake socket closed")
        let reader = Task {
            do { _ = try await phone.read(max: 1); XCTFail("expected closed peer") }
            catch MirrorError.closed { }
            catch { XCTFail("unexpected error: \(error)") }
            closed.fulfill()
        }
        await fulfillment(of: [closed], timeout: 3)
        await phone.close()
        await reader.value
    }

    func testLocalPassiveSenderReplicatesEncryptedData() async throws {
        let (phone, mac) = PipeEnd.pair()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MirrorFileStore(root: root)
        let key = MirrorWire.key(fromPassword: "local-test")
        let session = MirrorSession(transport: mac,
            config: .init(label: "Local Clone", key: key, role: .dialer, requestFullResend: true),
            store: store, emit: { _ in })
        let run = Task { try await session.run() }

        // Phone serverloop/testreceivemagic, followed by passivesender's
        // receivepassinit: the active receiver sends the first nonce half.
        let label = try await phone.readExactly(16)
        XCTAssertEqual(label, MirrorWire.paddedLabel("Local Clone"))
        let magic = try await phone.readExactly(14)
        XCTAssertEqual(Array(magic.prefix(10)), MirrorWire.sendMagicPrefix)
        XCTAssertEqual(magic.last, 0, "first Local sync must reset the phone's send progress")
        try await phone.write(MirrorWire.receiveMagic)
        let firstHalf = try await phone.readExactly(8)
        let secondHalf = [UInt8](repeating: 42, count: 8)
        try await phone.write(secondHalf)
        let sender = FakeSender(pipe: phone)
        sender.ctx = Ascon128a(key: key, nonce: firstHalf + secondHalf)
        try await sender.sendCommand(FakeSender.fileOnce("sensors/test.dat", offset: 0, data: [1, 2, 3, 4]))
        await phone.close()
        _ = try? await run.value
        let completed = await session.completedHandshake
        XCTAssertTrue(completed)
        XCTAssertEqual(store.read("sensors/test.dat", offset: 0, length: 4), [1, 2, 3, 4])
    }

    func testUnlabeledLocalPairingStartsWithMagicAndKeepsProgress() async throws {
        let (phone, mac) = PipeEnd.pair()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = MirrorSession(transport: mac,
            config: .init(label: "", key: nil, role: .dialer, requestFullResend: false),
            store: MirrorFileStore(root: root), emit: { _ in })
        let run = Task { try await session.run() }
        let magic = try await phone.readExactly(14)
        XCTAssertEqual(Array(magic.prefix(10)), MirrorWire.sendMagicPrefix)
        XCTAssertNotEqual(magic.last, 0)
        try await phone.write(MirrorWire.receiveMagic)
        await phone.close()
        _ = try? await run.value
        let completed = await session.completedHandshake
        XCTAssertTrue(completed)
    }

    func testSocketOpenDoesNotReportConnectedAndHandshakeFailureIsKept() async throws {
        let (phone, mac) = PipeEnd.pair()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var pairing = MirrorPairing(kind: .local, name: "test", label: "Local Clone", password: "")
        pairing.hosts = ["test"]
        let statuses = StatusLog()
        let failed = expectation(description: "handshake error displayed")
        let once = OnceFlag()
        let connection = LocalMirrorConnection(pairing: pairing, store: MirrorFileStore(root: root),
            status: { status in
                statuses.append(status)
                if case .failed(let reason) = status, reason == MirrorError.badMagic.localizedDescription { failed.fulfill() }
            }, events: { _ in }, connect: { _, _ in once.take() ? mac : nil })
        connection.start()
        _ = try await phone.readExactly(16 + 14)
        XCTAssertFalse(statuses.all.contains(where: \.isConnected))
        try await phone.write([UInt8](repeating: 0, count: 15))
        await fulfillment(of: [failed], timeout: 3)
        XCTAssertFalse(statuses.all.contains(where: \.isConnected))
        connection.stop()
        await phone.close()
    }
}

private final class StatusLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [MirrorLinkStatus] = []
    func append(_ value: MirrorLinkStatus) { lock.lock(); defer { lock.unlock() }; values.append(value) }
    var all: [MirrorLinkStatus] { lock.lock(); defer { lock.unlock() }; return values }
}
