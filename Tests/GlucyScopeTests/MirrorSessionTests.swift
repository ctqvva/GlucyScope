import XCTest
@testable import GlucyScope

/// In-memory duplex pipe standing in for TCP / the ICE channel.
final class PipeEnd: MirrorTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var inbox: [UInt8] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var closed = false
    weak var peer: PipeEnd?

    static func pair() -> (PipeEnd, PipeEnd) {
        let a = PipeEnd(), b = PipeEnd()
        a.peer = b
        b.peer = a
        return (a, b)
    }

    fileprivate func deliver(_ bytes: [UInt8]) {
        lock.lock()
        inbox += bytes
        let w = waiters
        waiters.removeAll()
        lock.unlock()
        w.forEach { $0.resume() }
    }

    func read(max: Int) async throws -> [UInt8] {
        while true {
            lock.lock()
            if !inbox.isEmpty {
                let n = min(max, inbox.count)
                let out = Array(inbox.prefix(n))
                inbox.removeFirst(n)
                lock.unlock()
                return out
            }
            if closed { lock.unlock(); throw MirrorError.closed }
            lock.unlock()
            await withCheckedContinuation { c in
                lock.lock()
                if !inbox.isEmpty || closed { lock.unlock(); c.resume() } else { waiters.append(c); lock.unlock() }
            }
        }
    }

    func readExactly(_ n: Int) async throws -> [UInt8] {
        var out: [UInt8] = []
        while out.count < n { out += try await read(max: n - out.count) }
        return out
    }

    func write(_ bytes: [UInt8]) async throws { peer?.deliver(bytes) }

    func close() async {
        lock.lock(); closed = true; let w = waiters; waiters.removeAll(); lock.unlock()
        w.forEach { $0.resume() }
        peer?.markClosed()
    }

    fileprivate func markClosed() {
        lock.lock(); closed = true; let w = waiters; waiters.removeAll(); lock.unlock()
        w.forEach { $0.resume() }
    }
}

/// A JugglucoNG sender transcribed from net/sendcommands.cpp and sender.cpp.
final class FakeSender {
    let pipe: PipeEnd
    var ctx: Ascon128a?
    init(pipe: PipeEnd) { self.pipe = pipe }

    /// Connect::shakehands + testsendmagic + sendpassinit (phone dials over ICE).
    func dial(label: String, key: [UInt8]?) async throws -> [UInt8] {
        try await pipe.write(MirrorWire.paddedLabel(label))
        try await pipe.write(MirrorWire.makeSendMagic(newConnection: false))
        let answer = try await pipe.readExactly(15)
        if let key {
            let mine = MirrorWire.randomBytes(8)
            try await pipe.write(mine)
            let theirs = try await pipe.readExactly(8)
            ctx = Ascon128a(key: key, nonce: mine + theirs)
        }
        return answer
    }

    /// gensendcommandpass(…, askack) with Connect::getack.
    func sendCommand(_ buf: [UInt8], ack: Bool = true) async throws {
        var plain: [UInt8] = []
        var comlen = buf.count
        var tussen = 0
        if ack {
            tussen = MirrorWire.align4(4 + buf.count) - (4 + buf.count)
            comlen = buf.count + tussen + 4
        }
        plain.appendLE(Int32(comlen))
        plain += buf
        if ack {
            plain += [UInt8](repeating: 0, count: tussen)
            plain.appendLE(UInt16(12)); plain.appendLE(UInt16(1))   // sendack
        }
        if plain.count < 16 { plain += [UInt8](repeating: 0, count: 16 - plain.count) }
        var ct = ctx!.encryptUpdate(plain)
        let (tail, tag) = ctx!.encryptFinal()
        ct += tail
        try await pipe.write(tag + ct)
        if ack {
            let reply = try await pipe.readExactly(4)
            XCTAssertEqual(reply.u32(0), MirrorWire.ackResult)
        }
    }

    /// Connect::receivecrypt (4 bytes after sopen).
    func receiveCrypt() async throws -> [UInt8]? {
        let buf = try await pipe.readExactly(20)
        var pt = ctx!.decryptUpdate(Array(buf[16...]))
        let (tail, ok) = ctx!.decryptFinal(expectedTag: Array(buf[0..<16]))
        pt += tail
        return ok ? pt : nil
    }

    /// receivedatapass_alg(messlen)
    func receiveData(_ messlen: Int) async throws -> [UInt8]? {
        let take = max(16, 4 + messlen)
        let buf = try await pipe.readExactly(16 + take)
        var pt = ctx!.decryptUpdate(Array(buf[16...]))
        let (tail, ok) = ctx!.decryptFinal(expectedTag: Array(buf[0..<16]))
        pt += tail
        return ok ? Array(pt[4..<(4 + messlen)]) : nil
    }

    static func fileOnce(_ name: String, offset: Int32, data: [UInt8], dowith: UInt16 = 0, extra: [UInt8] = []) -> [UInt8] {
        let nameBytes = Array(name.utf8) + [0]
        var buflen = 8 * 1 + nameBytes.count + 12 + data.count
        buflen = MirrorWire.align4(buflen) + extra.count
        var b: [UInt8] = []
        b.appendLE(UInt16(17)); b.appendLE(UInt16(nameBytes.count)); b.appendLE(Int32(buflen))
        b.appendLE(UInt16(1)); b.appendLE(dowith)
        b.appendLE(offset); b.appendLE(Int32(data.count))
        b += nameBytes + data
        b += [UInt8](repeating: 0, count: buflen - extra.count - b.count)
        b += extra
        return b
    }
}

final class MirrorSessionTests: XCTestCase {
    private func makeStore() -> MirrorFileStore {
        MirrorFileStore(root: FileManager.default.temporaryDirectory.appendingPathComponent("gs-mirror-\(UUID().uuidString)"))
    }

    private func scanData(t: UInt32, id: Int32, g: Int32) -> [UInt8] {
        var b: [UInt8] = []
        b.appendLE(t); b.appendLE(id); b.appendLE(g); b.appendLE(Int32(0)); b.appendLE(Float(0).bitPattern)
        return b
    }

    func testHybridResendIsRetriedUntilTheAuthenticatedUpdateCompletes() async throws {
        let sessions = HybridMirrorSessions(hasSynced: false)
        let store = makeStore()
        let key = MirrorWire.key(fromPassword: "initial-sync-key")
        let label = "Hybrid test"

        func runGeneration(with sessions: HybridMirrorSessions, senderKey: [UInt8],
                           file: [UInt8]? = nil, complete: Bool = false) async throws -> UInt8? {
            let (phone, mac) = PipeEnd.pair()
            let generation = Task {
                try await sessions.run(transport: mac, label: label, key: key, store: store, events: { _ in })
            }
            do {
                let phoneSender = FakeSender(pipe: phone)
                let magic = try await phoneSender.dial(label: label, key: senderKey)
                if let file {
                    try await phoneSender.sendCommand(FakeSender.fileOnce("sensors/test.dat", offset: 0, data: file))
                }
                if complete {
                    // Android sends the four-byte suptodate command after its complete update pass.
                    try await phoneSender.sendCommand([UInt8(MirrorCommand.upToDate.rawValue), 0, 0, 0], ack: false)
                }
                await phone.close()
                _ = await generation.result
                return magic.last
            } catch {
                await phone.close()
                _ = await generation.result
                throw error
            }
        }

        let wrongKey = MirrorWire.key(fromPassword: "wrong-sync-key")
        let badAuth = try await runGeneration(with: sessions, senderKey: wrongKey, complete: true)
        XCTAssertEqual(badAuth, 0)
        let interrupted = try await runGeneration(with: sessions, senderKey: key, file: [1, 2, 3])
        XCTAssertEqual(interrupted, 0, "unauthenticated completion must not count")
        XCTAssertEqual(store.read("sensors/test.dat", offset: 0, length: 3), [1, 2, 3])
        let firstSuccess = try await runGeneration(with: sessions, senderKey: key, file: [4, 5, 6], complete: true)
        XCTAssertEqual(firstSuccess, 0, "authenticated partial transfer still retries the full sync")
        XCTAssertEqual(store.read("sensors/test.dat", offset: 0, length: 3), [4, 5, 6])

        for _ in 0..<2 {
            let reconnect = try await runGeneration(with: sessions, senderKey: key)
            XCTAssertEqual(reconnect, MirrorWire.receiveMagic.last, "ICE reconnect keeps sender progress")
        }
        let relaunched = try await runGeneration(with: HybridMirrorSessions(hasSynced: true), senderKey: key)
        XCTAssertEqual(relaunched, MirrorWire.receiveMagic.last, "a loaded synced pairing keeps its cursor")
        let pairedAgain = try await runGeneration(with: HybridMirrorSessions(hasSynced: false), senderKey: key)
        XCTAssertEqual(pairedAgain, 0, "an explicit fresh pairing still requests a resend")
    }

    func testEncryptedSessionReplicatesFilesAndAnswersQueries() async throws {
        let (senderEnd, receiverEnd) = PipeEnd.pair()
        let store = makeStore()
        let password = "Ab3dEf6hJk9mNp2q"
        let key = MirrorWire.key(fromPassword: password)
        let events = EventLog()
        let session = MirrorSession(
            transport: receiverEnd,
            config: MirrorSessionConfig(label: "GlucyScope Test", key: key, role: .acceptor, requestFullResend: true),
            store: store, emit: { await events.add($0) })
        let run = Task { try await session.run() }

        let sender = FakeSender(pipe: senderEnd)
        let answer = try await sender.dial(label: "GlucyScope Test", key: key)
        XCTAssertEqual(Array(answer.prefix(11)), Array(MirrorWire.receiveMagic.prefix(11)))
        XCTAssertEqual(answer.last, 0, "first sync asks for a full resend")

        // sensors.dat: infoblock + one sensor "X-222227KUFY"
        var sensors = [UInt8](repeating: 0, count: 64)
        sensors.replaceSubrange(0..<4, with: [0, 0, 0, 0])            // last = 0
        sensors.replaceSubrange(32..<36, with: withUnsafeBytes(of: UInt32(1_792_000_000).littleEndian, Array.init))
        let name = Array("X-222227KUFY".utf8)
        sensors.replaceSubrange(40..<(40 + name.count), with: name)
        try await sender.sendCommand(FakeSender.fileOnce("sensors/sensors.dat", offset: 0, data: sensors))

        // polls via sopen / swrite / sclose
        var open: [UInt8] = []
        let path = Array("sensors/X-222227KUFY/polls.dat".utf8)
        open.appendLE(UInt16(1)); open.appendLE(UInt16(0)); open.appendLE(UInt32(path.count))
        open += path + [0]
        try await sender.sendCommand(open, ack: false)
        let fp = try await sender.receiveCrypt()
        XCTAssertNotNil(fp)
        let handle = fp!.i16(0)
        XCTAssertEqual(UInt16(bitPattern: fp!.i16(2)), ~UInt16(bitPattern: handle))
        let polls = scanData(t: 1_792_623_840, id: 0, g: 63) + scanData(t: 1_792_623_900, id: 1, g: 62)
        var write: [UInt8] = []
        write.appendLE(UInt16(3)); write.appendLE(handle); write.appendLE(UInt32(0)); write.appendLE(UInt32(polls.count))
        write += polls
        var close: [UInt8] = []
        close.appendLE(UInt16(4)); close.appendLE(handle)
        try await sender.sendCommand(write + close)

        // raw lane, with a stream-update flag for sensor 0
        var raw: [UInt8] = []
        raw.appendLE(UInt16(35)); raw.appendLE(UInt16(34))           // 3.5 / 3.4 mmol
        try await sender.sendCommand(FakeSender.fileOnce("sensors/X-222227KUFY/rawpolls.dat", offset: 0, data: raw,
                                                         dowith: MirrorWire.streamUpdateBit, extra: [0, 0, 0, 0]))

        // a hole must not overwrite an existing reading
        try await sender.sendCommand(FakeSender.fileOnce("sensors/X-222227KUFY/polls.dat", offset: 20,
                                                         data: scanData(t: 1_792_623_900, id: 1, g: 0)))

        // calibration profile
        let profile = #"{"version":2,"sensorId":"X-222227KUFY","autoEnabled":true,"calibrations":[{"timestamp":1792620000000,"sensorValue":4.0,"sensorValueRaw":4.1,"userValue":4.6,"isEnabled":true,"isRawMode":false}]}"#
        try await sender.sendCommand(FakeSender.fileOnce("mirror/calibration/X-222227KUFY.json", offset: 0, data: Array(profile.utf8)))

        // saskfile round trip and sasklastnum
        var ask: [UInt8] = []
        let askName = Array("sensors/sensors.dat".utf8) + [0]
        ask.appendLE(UInt16(15)); ask.appendLE(UInt16(askName.count)); ask.appendLE(UInt32(32)); ask.appendLE(UInt32(32))
        ask += askName
        ask += [UInt8](repeating: 0, count: MirrorWire.align4(ask.count) - ask.count)
        try await sender.sendCommand(ask, ack: false)
        let response = try await sender.receiveData(MirrorWire.align4(4 + 32))
        XCTAssertEqual(response!.i32(0), 32)
        XCTAssertEqual(Array(response![4..<36]), Array(sensors[32..<64]))
        var lastNum: [UInt8] = []
        lastNum.appendLE(UInt16(14)); lastNum.appendLE(UInt16(0))
        try await sender.sendCommand(lastNum, ack: false)
        let last = try await sender.receiveData(4)
        XCTAssertEqual(last!.i32(0), 0)

        await senderEnd.close()
        _ = try? await run.value

        let list = MirrorSensorData.sensors(in: store)
        XCTAssertEqual(list.map(\.name), ["X-222227KUFY"])
        XCTAssertEqual(list.first?.displayName, "X-222227KUFY")
        let readings = MirrorSensorData.readings(for: list[0], in: store)
        XCTAssertEqual(readings.map(\.autoMgdl), [63, 62], "hole kept the stored reading")
        XCTAssertEqual(readings[0].rawMgdl!, 35 * 18.0182 / 10, accuracy: 1e-9)
        let logged = await events.all
        XCTAssertTrue(logged.contains { if case .glucose(0) = $0 { return true }; return false })
        XCTAssertTrue(logged.contains { if case .calibrationProfile("X-222227KUFY", _) = $0 { return true }; return false })
    }

    func testShorterCalibrationSnapshotSurvivesReopeningTheStore() async throws {
        let (phone, mac) = PipeEnd.pair()
        let store = makeStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let key = MirrorWire.key(fromPassword: "snapshot-fixture")
        let events = EventLog()
        let session = MirrorSession(transport: mac,
            config: .init(label: "Clone", key: key, role: .acceptor, requestFullResend: false),
            store: store, emit: { await events.add($0) })
        let run = Task { try await session.run() }
        let sender = FakeSender(pipe: phone)
        _ = try await sender.dial(label: "Clone", key: key)

        let relative = "mirror/calibration/sensor.json"
        let longer = #"{"sensorId":"sensor","revision":4,"autoEnabled":true,"calibrations":[{"timestamp":1000,"sensorValue":5.0,"userValue":5.5}]}"#
        let deleted = #"{"sensorId":"sensor","revision":5,"autoEnabled":true,"calibrations":[]}"#
        let generic = "sensors/generic.dat"

        func send(_ path: String, _ bytes: [UInt8], offset: Int32 = 0) async throws {
            try await sender.sendCommand(FakeSender.fileOnce(path, offset: offset, data: bytes))
        }

        try await send(relative, Array(longer.utf8))
        try await send(relative, Array(deleted.utf8), offset: 1) // not a complete snapshot
        try await send(relative, Array(deleted.utf8.dropLast())) // incomplete JSON
        try await send(relative, Array(deleted.utf8) + [0, 0x7b]) // embedded terminator
        try await send(relative, Array(#"{"sensorId":"sensor"}"#.utf8)) // missing points
        try await send(relative, Array(#"{"sensorId":"sensor","calibrations":[{}]}"#.utf8))
        XCTAssertEqual(store.contents(relative), Array(longer.utf8), "invalid updates leave the last snapshot untouched")

        try await send(relative, Array(deleted.utf8))
        try await send(generic, [1, 2, 3, 4])
        try await send(generic, [9], offset: 1)
        await phone.close()
        _ = await run.result

        let reopened = MirrorFileStore(root: store.root)
        let bytes = try XCTUnwrap(reopened.contents(relative))
        XCTAssertEqual(bytes, Array(deleted.utf8), "a shorter snapshot must replace the old tail")
        let profile = try XCTUnwrap(CalibrationProfile(json: String(decoding: bytes, as: UTF8.self)))
        XCTAssertEqual(profile.revision, 5)
        XCTAssertTrue(profile.points.isEmpty)
        XCTAssertEqual(reopened.contents(generic), [1, 9, 3, 4], "generic Clone files still use positional writes")
        let emitted = await events.all.compactMap { event -> String? in
            if case .calibrationProfile("sensor", let json) = event { return json }
            return nil
        }
        XCTAssertEqual(emitted, [longer, deleted], "the live event carries the same validated snapshot")
        let file = try XCTUnwrap(reopened.url(for: relative))
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let directory = try FileManager.default.attributesOfItem(atPath: file.deletingLastPathComponent().path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual((directory[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }

    func testWrongPasswordIsRejected() async throws {
        let (senderEnd, receiverEnd) = PipeEnd.pair()
        let session = MirrorSession(
            transport: receiverEnd,
            config: MirrorSessionConfig(label: "L", key: MirrorWire.key(fromPassword: "right-password!!"), role: .acceptor, requestFullResend: false),
            store: makeStore(), emit: { _ in })
        let run = Task { try await session.run() }
        let sender = FakeSender(pipe: senderEnd)
        _ = try await sender.dial(label: "L", key: MirrorWire.key(fromPassword: "wrong-password!!"))
        try? await sender.sendCommand([4, 0, 0, 0], ack: false)
        do {
            try await run.value
            XCTFail("expected failure")
        } catch MirrorError.wrongPassword {
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testPasswordKeyDerivationMatchesJugglucoNG() {
        // Backup::setpass: pass[i] ^ remix[i], remix padding for short passwords.
        XCTAssertEqual(MirrorWire.key(fromPassword: "A").hex, "58eda04a949d0cd7824a74a90e71848b")
    }

    func testDefaultRendezvousHostMatchesHostselect() {
        // crc32("abc") = 0x352441c2 → % 4 = 2
        XCTAssertEqual(CRC32.checksum(Array("abc".utf8)), 0x3524_41C2)
        XCTAssertEqual(MirrorPairing.defaultRendezvousHost(for: "abc"), "azure.juggluco.nl")
    }

    func testCalibrationSinglePointOffset() {
        let profile = CalibrationProfile(json: #"{"sensorId":"S","autoEnabled":true,"applyToPast":true,"calibrations":[{"timestamp":1000,"sensorValue":5.0,"sensorValueRaw":0,"userValue":5.5,"isEnabled":true,"isRawMode":false}]}"#)!
        XCTAssertTrue(profile.isMmol)
        let lane = LaneCalibrator(profile: profile, raw: false)!
        let out = lane.calibrate(mgdl: 6.0 * 18.0182, timestampMs: 2000)
        XCTAssertEqual(out / 18.0182, 6.5, accuracy: 1e-4)
        XCTAssertNil(LaneCalibrator(profile: profile, raw: true), "raw lane not enabled")
    }
}

actor EventLog {
    var all: [MirrorEvent] = []
    func add(_ e: MirrorEvent) { all.append(e) }
}
