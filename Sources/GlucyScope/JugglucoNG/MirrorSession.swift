import Foundation
import OSLog

// MARK: - Transport abstraction
//
// TCP is a byte stream; the ICE transport delivers whole messages, but the
// mirror protocol only ever reads exact byte counts from the front, so both
// look the same through `read(max:)` (which returns at least one byte, or
// throws once the peer is gone). Each `write` is one message on ICE.

protocol MirrorTransport: AnyObject, Sendable {
    func read(max: Int) async throws -> [UInt8]
    func write(_ bytes: [UInt8]) async throws
    func close() async
}

enum MirrorError: Error, LocalizedError {
    case closed
    case badMagic
    case selfConnection
    case labelMismatch
    case wrongPassword
    case protocolViolation(String)
    case stoppedBySender

    var errorDescription: String? {
        switch self {
        case .closed: return "Connection closed"
        case .badMagic: return "Peer is not a Juggluco mirror"
        case .selfConnection: return "Refusing to connect to myself"
        case .labelMismatch: return "Pairing label differs"
        case .wrongPassword: return "Encrypted with a different password"
        case .protocolViolation(let what): return "Protocol error: \(what)"
        case .stoppedBySender: return "Sender stopped mirroring"
        }
    }
}

enum MirrorEvent: Sendable {
    case handshakeCompleted
    case filesChanged(Set<String>)
    case glucose(sensorIndex: Int)
    case calibrationProfile(serial: String, json: String)
    case devicesReset
    case upToDate
}

enum MirrorHandshakeRole: Sendable {
    /// The sender dialed us (Hybrid ICE `receiveConnect`): read label + magic,
    /// answer magic, read the dialer's nonce half, send ours.
    case acceptor
    /// We dialed a passive sender (Local TCP active receive): send label +
    /// magic, read the answer, send our nonce half first.
    case dialer
}

struct MirrorSessionConfig: Sendable {
    var label: String
    var key: [UInt8]?            // nil = unencrypted mirror
    var role: MirrorHandshakeRole
    /// Answer the handshake with a zeroed final magic byte so the sender
    /// forgets its progress and resends everything (first sync).
    var requestFullResend: Bool
}

// MARK: - MirrorSession (receiver side of getcommand.cpp)

actor MirrorSession {
    private(set) var completedHandshake = false
    private let transport: MirrorTransport
    private let config: MirrorSessionConfig
    private let store: MirrorFileStore
    private let emit: @Sendable (MirrorEvent) async -> Void
    private let log = Logger(subsystem: "com.glucyscope.app", category: "mirror")

    private var pending: [UInt8] = []
    private var pendingStart = 0
    private var cipher: Ascon128a?
    private var ownMagic: [UInt8] = []
    private var changed: Set<String> = []
    private var openPaths: [Int16: String] = [:]

    init(transport: MirrorTransport, config: MirrorSessionConfig, store: MirrorFileStore,
         emit: @escaping @Sendable (MirrorEvent) async -> Void) {
        self.transport = transport
        self.config = config
        self.store = store
        self.emit = emit
    }

    /// Runs until the connection ends; throws the reason.
    func run() async throws {
        try await handshake()
        completedHandshake = true
        await emit(.handshakeCompleted)
        if cipher != nil {
            while true { try await receiveEncryptedFrame() }
        } else {
            try await receivePlainStream()
        }
    }

    // MARK: Handshake

    private func handshake() async throws {
        let label = MirrorWire.paddedLabel(config.label)
        switch config.role {
        case .acceptor:
            let theirLabel = try await readExactly(MirrorWire.labelLength)
            guard theirLabel == label else { throw MirrorError.labelMismatch }
            let magic = try await readExactly(MirrorWire.sendMagicLength)
            guard Array(magic.prefix(10)) == MirrorWire.sendMagicPrefix else { throw MirrorError.badMagic }
            var answer = MirrorWire.receiveMagic
            if config.requestFullResend { answer[answer.count - 1] = 0 }
            try await transport.write(answer)
        case .dialer:
            ownMagic = MirrorWire.makeSendMagic(newConnection: config.requestFullResend)
            if !config.label.isEmpty { try await transport.write(label) }
            try await transport.write(ownMagic)
            let answer = try await readExactly(MirrorWire.receiveMagic.count)
            guard Array(answer.prefix(answer.count - 4)) == Array(MirrorWire.receiveMagic.prefix(answer.count - 4)) else {
                throw MirrorError.badMagic
            }
        }
        guard let key = config.key else { return }
        var nonce: [UInt8]
        switch config.role {
        case .acceptor:
            nonce = try await readExactly(MirrorWire.nonceHalfLength)
            let mine = MirrorWire.randomBytes(MirrorWire.nonceHalfLength)
            try await transport.write(mine)
            nonce += mine
        case .dialer:
            nonce = MirrorWire.randomBytes(MirrorWire.nonceHalfLength)
            try await transport.write(nonce)
            nonce += try await readExactly(MirrorWire.nonceHalfLength)
        }
        cipher = Ascon128a(key: key, nonce: nonce)
    }

    // MARK: Encrypted frames (Connect::getcom)

    private func receiveEncryptedFrame() async throws {
        let tag = try await readExactly(MirrorWire.tagLength)
        let head = try await readExactly(16)
        var plain = cipher!.decryptUpdate(head)
        guard plain.count >= 4 else { throw MirrorError.wrongPassword }
        let length = Int(plain.i32(0))
        guard length >= 0, length <= MirrorWire.maximumFrame else { throw MirrorError.wrongPassword }
        let total = max(16, length + 4)
        if total > 16 {
            let rest = try await readExactly(total - 16)
            plain += cipher!.decryptUpdate(rest)
        }
        let (tail, valid) = cipher!.decryptFinal(expectedTag: tag)
        guard valid else { throw MirrorError.wrongPassword }
        plain += tail
        let commands = Array(plain[4..<(4 + length)])
        var offset = 0
        try await interpret(commands, offset: &offset, complete: true)
        await flushEvents()
    }

    // MARK: Plain stream (Connect::getcommandsnopass)

    private func receivePlainStream() async throws {
        var buffer = Array(pending[pendingStart...])
        pending.removeAll()
        pendingStart = 0
        while true {
            var offset = 0
            try await interpret(buffer, offset: &offset, complete: false)
            buffer.removeFirst(offset)
            await flushEvents()
            buffer += try await transport.read(max: 1 << 20)
        }
    }

    // MARK: Command interpreter (Connect::interpret)

    /// Processes whole commands from `data`, advancing `offset`. With
    /// `complete == false` it stops at the first incomplete command.
    private func interpret(_ data: [UInt8], offset: inout Int, complete: Bool) async throws {
        while offset < data.count {
            if data.count - offset < 2 {
                if complete { throw MirrorError.protocolViolation("truncated command") }
                return
            }
            guard let length = commandLength(data, offset) else {
                if complete { throw MirrorError.protocolViolation("truncated header") }
                return
            }
            if offset + length > data.count {
                if complete { throw MirrorError.protocolViolation("truncated body") }
                return
            }
            let raw = data.u16(offset)
            guard let command = MirrorCommand(rawValue: raw) else {
                throw MirrorError.protocolViolation("unknown command \(raw)")
            }
            try await execute(command, data, offset, length)
            offset = min(data.count, MirrorWire.align4(offset + length))
        }
    }

    /// Byte length of the command at `at`, or nil if its header is incomplete.
    private func commandLength(_ d: [UInt8], _ at: Int) -> Int? {
        let have = d.count - at
        func need(_ n: Int) -> Bool { have >= n }
        switch MirrorCommand(rawValue: d.u16(at)) {
        case .open: return need(8) ? 8 + Int(d.u32(at + 4)) + 1 : nil
        case .makeLength, .numLastPos: return 8
        case .write: return need(12) ? 12 + Int(d.u32(at + 8)) : nil
        case .numInit: return 16
        case .nums: return need(8) ? Int(d.u32(at + 4)) : nil
        case .askFile: return need(12) ? 12 + Int(d.u16(at + 2)) : nil
        case .fileOnce: return need(8) ? Int(d.i32(at + 4)) : nil
        default: return 4
        }
    }

    private func execute(_ command: MirrorCommand, _ d: [UInt8], _ at: Int, _ length: Int) async throws {
        switch command {
        case .ack:
            var ack: [UInt8] = []
            ack.appendLE(MirrorWire.ackResult)
            try await transport.write(ack)

        case .open:
            let nameLength = Int(d.u32(at + 4))
            let name = String(decoding: d[(at + 8)..<(at + 8 + nameLength)], as: UTF8.self)
            let handle = store.open(name)
            if handle >= 0 { openPaths[handle] = name }
            var reply: [UInt8] = []
            reply.appendLE(handle)
            reply.appendLE(~handle)
            try await sendCrypt(reply)

        case .makeLength:
            let handle = d.i16(at + 2)
            guard store.makeLength(handle, d.u32(at + 4)) else { throw MirrorError.protocolViolation("mklen") }
            if let path = openPaths[handle] { changed.insert(path) }

        case .write:
            let handle = d.i16(at + 2)
            let off = d.u32(at + 4)
            let len = Int(d.u32(at + 8))
            guard store.write(handle, offset: off, bytes: d[(at + 12)..<(at + 12 + len)]) else {
                throw MirrorError.protocolViolation("write")
            }
            if let path = openPaths[handle] { changed.insert(path) }

        case .close:
            let handle = d.i16(at + 2)
            openPaths.removeValue(forKey: handle)
            guard store.close(handle) else { throw MirrorError.protocolViolation("close") }

        case .fileOnce:
            try await fileOnce(d, at, length)

        case .askFile:
            let nameLength = Int(d.u16(at + 2))
            let off = d.u32(at + 4)
            let len = d.u32(at + 8)
            guard nameLength > 0, len <= 64 * 1024 * 1024 else { throw MirrorError.protocolViolation("askfile") }
            let name = d.cString(at + 12, maxLength: nameLength)
            // Clone history-recovery virtual files are not offered: answering
            // "missing" makes the sender treat us as a send-only peer.
            let content = name.hasPrefix("mirror/backfill/") ? nil : store.read(name, offset: off, length: len)
            var response: [UInt8] = []
            response.appendLE(Int32(content.map { $0.count } ?? -1))
            response += content ?? []
            let wire = MirrorWire.align4(4 + Int(len))
            response += [UInt8](repeating: 0, count: max(0, wire - response.count))
            try await sendNoAck(response)

        case .askLastNum:
            let dbase = Int(d.u16(at + 2))
            var reply: [UInt8] = []
            reply.appendLE(Int32(numLastPosition(dbase)))
            try await sendNoAck(reply)

        case .nums:
            storeNums(d, at, length)

        case .numInit:
            let ident = d.u64(at + 8)
            initNums(dbase: ident != 0 ? 1 : 0, first: d.u32(at + 4))

        case .numLastPos:
            setNumLastPosition(dbase: Int(d.u16(at + 2)), d.u32(at + 4))

        case .glucose:
            await flushEvents()
            await emit(.glucose(sensorIndex: Int(d.u16(at + 2))))

        case .resetDevices:
            await flushEvents()
            await emit(.devicesReset)

        case .upToDate:
            await emit(.upToDate)

        case .backupStop:
            throw MirrorError.stoppedBySender

        case .backup, .render, .wakeupStream, .startSendCalibrate, .blueWatch, .newNums:
            break
        }
    }

    private func fileOnce(_ d: [UInt8], _ at: Int, _ length: Int) async throws {
        guard length >= 12 else { throw MirrorError.protocolViolation("fileonce size") }
        let nameLength = Int(d.u16(at + 2))
        let count = Int(d.u16(at + 8))
        let dowith = d.u16(at + 10)
        let pathOffset = at + 12 + count * 8
        guard count > 0, nameLength > 0, pathOffset + nameLength <= at + length else {
            throw MirrorError.protocolViolation("fileonce layout")
        }
        let name = d.cString(pathOffset, maxLength: nameLength)
        var cursor = pathOffset + nameLength
        var segments: [(offset: Int, bytes: ArraySlice<UInt8>)] = []
        for i in 0..<count {
            let off = Int(d.i32(at + 12 + i * 8))
            let len = Int(d.i32(at + 16 + i * 8))
            guard off >= 0, len >= 0, cursor + len <= at + length else {
                throw MirrorError.protocolViolation("fileonce segment")
            }
            segments.append((off, d[cursor..<(cursor + len)]))
            cursor += len
        }
        if name.hasPrefix("mirror/backfill/") {
            return // history-recovery staging is not supported; accept and drop
        }
        let calibrationPrefix = "mirror/calibration/"
        if name.hasPrefix(calibrationPrefix), name.hasSuffix(".json") {
            let serial = String(name.dropFirst(calibrationPrefix.count).dropLast(".json".count))
            guard !serial.isEmpty, serial != ".", serial != "..",
                  !serial.contains("/"), !serial.contains("\\\\") else { return }

            // The sender sends a complete JSON document at offset zero. Accept
            // contiguous segments, but never let a fragment modify the last good profile.
            var payload: [UInt8] = []
            for segment in segments.sorted(by: { $0.offset < $1.offset }) {
                guard segment.offset == payload.count, !segment.bytes.isEmpty else { return }
                payload += segment.bytes
            }
            // Older callers may include a string terminator in the payload.
            while payload.last == 0 { payload.removeLast() }
            guard let json = String(bytes: payload, encoding: .utf8),
                  CalibrationProfile.isCompleteSnapshot(Data(payload)) else { return }
            guard store.replaceSnapshot(name, bytes: payload) else {
                throw MirrorError.protocolViolation("calibration snapshot write")
            }
            await emit(.calibrationProfile(serial: serial, json: json))
        } else {
            guard store.writeOnce(name, segments: segments) else { throw MirrorError.protocolViolation("fileonce write") }
        }
        changed.insert(name)
        if dowith & MirrorWire.streamUpdateBit != 0, dowith & MirrorWire.calibratedUpdateBits != MirrorWire.calibratedUpdateBits {
            await flushEvents()
            await emit(.glucose(sensorIndex: Int(dowith & MirrorWire.sensorIndexMask)))
        }
    }

    // MARK: Treatments ("nums") — stored as Num records under nums/<dbase>.dat

    private func numPath(_ dbase: Int) -> String { "glucyscope-nums/\(dbase).dat" }
    private func numStatePath(_ dbase: Int) -> String { "glucyscope-nums/\(dbase).last" }

    private func numLastPosition(_ dbase: Int) -> Int {
        guard let bytes = store.contents(numStatePath(dbase)), bytes.count >= 4 else { return 0 }
        return Int(bytes.i32(0))
    }

    private func setNumLastPosition(dbase: Int, _ position: UInt32) {
        var bytes: [UInt8] = []
        bytes.appendLE(Int32(bitPattern: position))
        _ = store.writeOnce(numStatePath(dbase), segments: [(0, bytes[...])])
    }

    private func initNums(dbase: Int, first: UInt32) {
        if numLastPosition(dbase) < Int(first) { setNumLastPosition(dbase: dbase, first) }
    }

    private func storeNums(_ d: [UInt8], _ at: Int, _ length: Int) {
        let dbase = Int(d[at + 2])
        let spans = Int(d[at + 3])
        let last = d.u32(at + 12)
        var cursor = at + 16
        var segments: [(offset: Int, bytes: ArraySlice<UInt8>)] = []
        for _ in 0..<spans {
            guard cursor + 8 <= at + length else { break }
            let off = Int(d.u32(cursor))
            let n = Int(d.u32(cursor + 4))
            cursor += 8
            let bytes = n * 16
            guard cursor + bytes <= at + length else { break }
            segments.append((off * 16, d[cursor..<(cursor + bytes)]))
            cursor += bytes
        }
        if !segments.isEmpty { _ = store.writeOnce(numPath(dbase), segments: segments) }
        setNumLastPosition(dbase: dbase, last)
        changed.insert(numPath(dbase))
    }

    // MARK: Replies

    /// Connect::sendcrypt — tag followed by the encrypted bytes (no length).
    private func sendCrypt(_ bytes: [UInt8]) async throws {
        guard cipher != nil else { try await transport.write(bytes); return }
        var ct = cipher!.encryptUpdate(bytes)
        let (tail, tag) = cipher!.encryptFinal()
        ct += tail
        try await transport.write(tag + ct)
    }

    /// Connect::r_noacksendcommand — length-prefixed, padded to ≥16 bytes.
    private func sendNoAck(_ bytes: [UInt8]) async throws {
        guard cipher != nil else { try await transport.write(bytes); return }
        var plain: [UInt8] = []
        plain.appendLE(Int32(bytes.count))
        plain += bytes
        if plain.count < 16 { plain += [UInt8](repeating: 0, count: 16 - plain.count) }
        var ct = cipher!.encryptUpdate(plain)
        let (tail, tag) = cipher!.encryptFinal()
        ct += tail
        try await transport.write(tag + ct)
    }

    // MARK: Helpers

    private func flushEvents() async {
        guard !changed.isEmpty else { return }
        let paths = changed
        changed.removeAll()
        await emit(.filesChanged(paths))
    }

    private func readExactly(_ n: Int) async throws -> [UInt8] {
        while pending.count - pendingStart < n {
            let chunk = try await transport.read(max: max(n - (pending.count - pendingStart), 64 * 1024))
            guard !chunk.isEmpty else { throw MirrorError.closed }
            if pendingStart > 0 {
                pending.removeFirst(pendingStart)
                pendingStart = 0
            }
            pending += chunk
        }
        let out = Array(pending[pendingStart..<(pendingStart + n)])
        pendingStart += n
        if pendingStart == pending.count {
            pending.removeAll(keepingCapacity: true)
            pendingStart = 0
        }
        return out
    }
}
