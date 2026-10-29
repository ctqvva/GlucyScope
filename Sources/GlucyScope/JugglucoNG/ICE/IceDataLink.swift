import Foundation

// MARK: - JugglucoNG reliable message transport over ICE (net/ICE/ICE_data.cpp)
//
// Every datagram starts with an 8-byte `udp_header`:
//   u32: rel_msec:25 | com:3 | side:1 | fin:1 | ack:1   (LSB first)
//   u16 trans_id, u16 index
// A message is sent only after the reader ASKs for its transaction id, as
// DATA packets of ≤1192 payload bytes; every packet is acknowledged by echoing
// its header with ack=1, the final (fin) packet is sent only once all others
// are acknowledged. START/SHUTDOWN/END frame the session. Each peer runs two
// channels: icedata[0] (its sender role, header side = its side) and
// icedata[1] (receiver role, side = !its side); packets are routed by
// `header.side != mySide`.

struct UDPHeader: Equatable {
    enum Command: UInt32 { case data = 0, ask, shutdown, start, end }
    var relMsec: UInt32
    var command: Command
    var side: Bool
    var fin: Bool
    var ack: Bool
    var transaction: UInt16
    var index: UInt16

    static let size = 8

    init(relMsec: UInt32, command: Command, side: Bool, fin: Bool = false, ack: Bool = false, transaction: UInt16, index: UInt16 = 0) {
        self.relMsec = relMsec & 0x1FF_FFFF
        self.command = command
        self.side = side
        self.fin = fin
        self.ack = ack
        self.transaction = transaction
        self.index = index
    }

    init?(_ d: [UInt8]) {
        guard d.count >= Self.size else { return nil }
        let w = d.u32(0)
        guard let c = Command(rawValue: (w >> 25) & 0x7) else { return nil }
        relMsec = w & 0x1FF_FFFF
        command = c
        side = (w >> 28) & 1 == 1
        fin = (w >> 29) & 1 == 1
        ack = (w >> 30) & 1 == 1
        transaction = d.u16(4)
        index = d.u16(6)
    }

    var bytes: [UInt8] {
        var w = relMsec & 0x1FF_FFFF
        w |= command.rawValue << 25
        if side { w |= 1 << 28 }
        if fin { w |= 1 << 29 }
        if ack { w |= 1 << 30 }
        var out: [UInt8] = []
        out.appendLE(w)
        out.appendLE(transaction)
        out.appendLE(index)
        return out
    }
}

/// Both ICE_data channels plus the START handshake. Confined to `queue`.
final class IceDataLink {
    static let packetSize = 1200
    static let dataUnit = packetSize - UDPHeader.size
    static let sendWindow = 4096

    let queue: DispatchQueue
    let mySide: Bool
    private let send: ([UInt8]) -> Bool
    private let startTime = Date()
    private(set) var channels: [Channel] = []

    private var startAcknowledged = false
    private var otherStarted = false
    private var startWaiters: [(Result<Void, Error>) -> Void] = []
    private var closed = false
    var onPeerEnded: (() -> Void)?

    init(queue: DispatchQueue, side: Bool, send: @escaping ([UInt8]) -> Bool) {
        self.queue = queue
        self.mySide = side
        self.send = send
        channels = [Channel(link: self, side: side), Channel(link: self, side: !side)]
    }

    /// The channel the mirror receiver uses (icedata[1], r_recvni / r_sendni).
    var receiverChannel: Channel { channels[1] }

    func relMsec() -> UInt32 { UInt32(Date().timeIntervalSince(startTime) * 10_000) & 0x1FF_FFFF }

    @discardableResult
    func transmit(_ header: UDPHeader, _ payload: ArraySlice<UInt8> = []) -> Bool {
        send(header.bytes + payload)
    }

    // MARK: Inbound

    func handle(_ datagram: [UInt8]) {
        guard !closed, let header = UDPHeader(datagram) else { return }
        if header.command == .start {
            handleStart(header)
            return
        }
        channels[header.side != mySide ? 1 : 0].handle(header, datagram)
    }

    // MARK: START handshake (ICE_data::sendStart / on_recv START)

    /// Sends START until acknowledged; completes once the peer started too.
    func start(_ completion: @escaping (Result<Void, Error>) -> Void) {
        if closed { completion(.failure(MirrorError.closed)); return }
        sendStartLoop(attempt: 0)
        if startAcknowledged && otherStarted { completion(.success(())) } else { startWaiters.append(completion) }
    }

    private func sendStartLoop(attempt: Int) {
        guard !closed, !startAcknowledged, attempt < 30 else { return }
        transmit(UDPHeader(relMsec: relMsec(), command: .start, side: channels[1].side, transaction: channels[1].sendTransaction))
        queue.asyncAfter(deadline: .now() + .milliseconds(attempt < 5 ? 1000 : 2000)) { [weak self] in
            self?.sendStartLoop(attempt: attempt + 1)
        }
    }

    private func handleStart(_ header: UDPHeader) {
        if header.ack {
            startAcknowledged = true
        } else {
            var echo = header
            echo.ack = true
            transmit(echo)
            if !otherStarted {
                otherStarted = true
                if !startAcknowledged { sendStartLoop(attempt: 0) }
            }
        }
        if startAcknowledged && otherStarted {
            let waiters = startWaiters
            startWaiters.removeAll()
            waiters.forEach { $0(.success(())) }
        }
    }

    func shutdown(notifyPeer: Bool) {
        guard !closed else { return }
        if notifyPeer {
            for _ in 0..<2 {
                transmit(UDPHeader(relMsec: relMsec(), command: .shutdown, side: channels[1].side, transaction: channels[1].sendTransaction))
                transmit(UDPHeader(relMsec: relMsec(), command: .end, side: channels[0].side, transaction: channels[0].sendTransaction))
            }
        }
        closed = true
        channels.forEach { $0.fail(MirrorError.closed) }
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0(.failure(MirrorError.closed)) }
    }

    fileprivate func peerEnded() {
        onPeerEnded?()
    }

    // MARK: - Channel (one ICE_data)

    final class Channel {
        unowned let link: IceDataLink
        let side: Bool
        fileprivate(set) var sendTransaction: UInt16 = 0
        private var receiveTransaction: UInt16 = 0
        private var shutdown = false
        private var failure: Error?

        // Receive state
        private var receiveBuffer: [UInt8] = []
        private var receiveLength = 0
        private var ready: [UInt8] = []
        private var readyOffset = 0
        private var askedData = false
        private var askCount = 0
        private var askStarted = Date()
        private var reader: (max: Int, completion: (Result<[UInt8], Error>) -> Void)?
        private var askTimerArmed = false

        // Send state
        private var peerRequested = false
        private var writing = false
        private var writeQueue: [([UInt8], (Result<Void, Error>) -> Void)] = []
        private var acknowledged: [Bool] = []
        private var lastPacket = 0
        private var nextAck = 0
        private var finalAcked = false
        private var message: [UInt8] = []
        private var rtoMs: Double = 1000
        private var srtt: Double = 0
        private var rttvar: Double = 0
        private var sendStartedAt = Date()
        private var requestWaitStarted = Date()

        init(link: IceDataLink, side: Bool) {
            self.link = link
            self.side = side
        }

        // MARK: Reading (ICE_data::receive)

        func read(max: Int, _ completion: @escaping (Result<[UInt8], Error>) -> Void) {
            reader = (max, completion)
            serveReader()
        }

        private func serveReader() {
            guard let pending = reader else { return }
            if let failure {
                reader = nil
                pending.completion(.failure(failure))
                return
            }
            if readyOffset < ready.count {
                reader = nil
                let n = Swift.min(pending.max, ready.count - readyOffset)
                let out = Array(ready[readyOffset..<(readyOffset + n)])
                readyOffset += n
                if readyOffset == ready.count {
                    ready.removeAll()
                    readyOffset = 0
                    askedData = false
                }
                pending.completion(.success(out))
                return
            }
            if !askedData { ask() }
        }

        private func ask() {
            if askCount == 0 { askStarted = Date() }
            askCount += 1
            link.transmit(UDPHeader(relMsec: link.relMsec(), command: .ask, side: side, transaction: receiveTransaction))
            armAskTimer()
        }

        private func armAskTimer() {
            guard !askTimerArmed else { return }
            askTimerArmed = true
            let delay = Swift.min(30_000.0, rtoMs * 2 * Double(askCount))
            link.queue.asyncAfter(deadline: .now() + .milliseconds(Int(delay))) { [weak self] in
                guard let self else { return }
                self.askTimerArmed = false
                guard self.failure == nil, self.reader != nil, !self.askedData, self.readyOffset >= self.ready.count else { return }
                if self.askCount > 10 && Date().timeIntervalSince(self.askStarted) > 180 {
                    self.fail(MirrorError.closed)
                    return
                }
                self.ask()
            }
        }

        private func wakeReaders() { serveReader() }

        // MARK: Writing (ICE_data::senddata)

        func write(_ bytes: [UInt8], _ completion: @escaping (Result<Void, Error>) -> Void) {
            if let failure { completion(.failure(failure)); return }
            writeQueue.append((bytes, completion))
            pumpWrites()
        }

        private func pumpWrites() {
            guard !writing, failure == nil, !writeQueue.isEmpty else { return }
            if !peerRequested {
                // Wait (≤30 s) for the reader's ASK for this transaction.
                requestWaitStarted = Date()
                link.queue.asyncAfter(deadline: .now() + .seconds(30)) { [weak self] in
                    guard let self, !self.writing, !self.peerRequested, !self.writeQueue.isEmpty,
                          Date().timeIntervalSince(self.requestWaitStarted) >= 29.5 else { return }
                    self.fail(MirrorError.closed)
                }
                return
            }
            writing = true
            message = writeQueue[0].0
            lastPacket = Swift.max(0, (message.count - 1) / IceDataLink.dataUnit)
            acknowledged = [Bool](repeating: false, count: lastPacket + 1)
            nextAck = 0
            finalAcked = false
            sendStartedAt = Date()
            for index in 0..<lastPacket { sendPacket(index) }
            if lastPacket == 0 { sendPacket(0) }
            scheduleRetransmit(round: 1)
        }

        private func sendPacket(_ index: Int) {
            let start = index * IceDataLink.dataUnit
            let end = Swift.min(message.count, start + IceDataLink.dataUnit)
            let fin = index == lastPacket
            link.transmit(UDPHeader(relMsec: link.relMsec(), command: .data, side: side, fin: fin,
                                    transaction: sendTransaction, index: UInt16(index)),
                          message[start..<end])
        }

        private func scheduleRetransmit(round: Int) {
            let transaction = sendTransaction
            link.queue.asyncAfter(deadline: .now() + .milliseconds(Int(rtoMs))) { [weak self] in
                guard let self, self.writing, self.sendTransaction == transaction, self.failure == nil else { return }
                if Date().timeIntervalSince(self.sendStartedAt) * 1000 > self.rtoMs * 16 * Double(Swift.max(1, round / 8 + 1)) && round > 16 {
                    self.fail(MirrorError.closed)
                    return
                }
                if self.nextAck < self.lastPacket {
                    for index in self.nextAck..<self.lastPacket where !self.acknowledged[index] { self.sendPacket(index) }
                } else if !self.acknowledged[self.lastPacket] {
                    self.sendPacket(self.lastPacket)
                }
                self.scheduleRetransmit(round: round + 1)
            }
        }

        private func finishWrite() {
            writing = false
            peerRequested = false
            sendTransaction &+= 1
            let (_, completion) = writeQueue.removeFirst()
            completion(.success(()))
            pumpWrites()
        }

        private func updateRTO(_ rttMs: Double) {
            // Jacobson, as ICE_data::setRTO (RTO = SRTT + 4·RTTVAR + 100 ms).
            if srtt == 0 {
                srtt = rttMs
                rttvar = rttMs / 2
            } else {
                rttvar = 0.75 * rttvar + 0.25 * abs(srtt - rttMs)
                srtt = 0.875 * srtt + 0.125 * rttMs
            }
            rtoMs = Swift.max(150, srtt + 4 * rttvar + 100)
        }

        // MARK: Inbound (ICE_data::on_recv)

        fileprivate func handle(_ h: UDPHeader, _ datagram: [UInt8]) {
            switch h.command {
            case .ask:
                if shutdown { return }
                if !h.ack {
                    var accepted = h.transaction == sendTransaction
                    if !accepted, writing, h.transaction == sendTransaction &+ 1 {
                        // The reader asking for N+1 proves it holds N completely.
                        finishWrite()
                        accepted = h.transaction == sendTransaction
                    }
                    guard accepted else { return }
                    var echo = h
                    echo.ack = true
                    link.transmit(echo)
                    peerRequested = true
                    pumpWrites()
                } else if h.transaction == receiveTransaction {
                    askedData = true
                }

            case .data:
                if shutdown { return }
                if h.ack {
                    guard writing, h.transaction == sendTransaction, Int(h.index) < acknowledged.count else { return }
                    let rtt = Double((link.relMsec() &- h.relMsec) & 0x1FF_FFFF) / 10
                    if rtt < 60_000 { updateRTO(rtt) }
                    acknowledged[Int(h.index)] = true
                    if h.fin {
                        finishWrite()
                    } else {
                        while nextAck < lastPacket && acknowledged[nextAck] { nextAck += 1 }
                        if nextAck == lastPacket && !acknowledged[lastPacket] && lastPacket > 0 {
                            sendPacket(lastPacket)
                        }
                    }
                    return
                }
                guard Self.idSmallerOrEqual(h.transaction, receiveTransaction) else { return }
                var echo = h
                echo.ack = true
                link.transmit(echo)
                guard h.transaction == receiveTransaction, Int(h.index) < IceDataLink.sendWindow else { return }
                askedData = true
                let payload = datagram[UDPHeader.size...]
                let position = Int(h.index) * IceDataLink.dataUnit
                if receiveBuffer.count < position + payload.count {
                    receiveBuffer += [UInt8](repeating: 0, count: position + payload.count - receiveBuffer.count)
                }
                receiveBuffer.replaceSubrange(position..<(position + payload.count), with: payload)
                receiveLength = Swift.max(receiveLength, position + payload.count)
                if h.fin {
                    ready += receiveBuffer.prefix(position + payload.count)
                    receiveBuffer.removeAll(keepingCapacity: true)
                    receiveLength = 0
                    receiveTransaction &+= 1
                    askCount = 0
                    wakeReaders()
                }

            case .shutdown:
                if !h.ack {
                    var echo = h
                    echo.ack = true
                    link.transmit(echo)
                    fail(MirrorError.closed)
                }

            case .end:
                if !h.ack {
                    var echo = h
                    echo.ack = true
                    link.transmit(echo)
                    link.peerEnded()
                }

            case .start:
                break
            }
        }

        fileprivate func fail(_ error: Error) {
            guard failure == nil else { return }
            failure = error
            shutdown = true
            wakeReaders()
            let writes = writeQueue
            writeQueue.removeAll()
            writing = false
            writes.forEach { $0.1(.failure(error)) }
        }

        static func idSmallerOrEqual(_ prev: UInt16, _ next: UInt16) -> Bool {
            prev <= next ? (next - prev) < 500 : (prev - next) > (UInt16.max - 500)
        }
    }
}

// MARK: - MirrorTransport adapter over the receiver channel

final class IceMirrorTransport: MirrorTransport, @unchecked Sendable {
    private let link: IceDataLink
    private let onClose: @Sendable () -> Void

    init(link: IceDataLink, onClose: @escaping @Sendable () -> Void) {
        self.link = link
        self.onClose = onClose
    }

    func read(max: Int) async throws -> [UInt8] {
        let link = self.link
        return try await withCheckedThrowingContinuation { c in
            link.queue.async { link.receiverChannel.read(max: max) { c.resume(with: $0) } }
        }
    }

    func write(_ bytes: [UInt8]) async throws {
        let link = self.link
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            link.queue.async { link.receiverChannel.write(bytes) { c.resume(with: $0) } }
        }
    }

    func close() async {
        let link = self.link
        link.queue.async { link.shutdown(notifyPeer: true) }
        onClose()
    }
}
