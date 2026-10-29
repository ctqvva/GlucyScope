import Foundation
import OSLog

// MARK: - ICE agent (RFC 8445), interoperable with libjuice 1.6
//
// JugglucoNG's Clone uses libjuice. Its side 0 (the phone sender) creates the
// offer and becomes CONTROLLING; we set its offer before producing our answer,
// which makes us CONTROLLED: we answer checks, run our own checks (needed to
// open NATs), accept USE-CANDIDATE nominations, keep consent fresh, and send
// application datagrams on the selected pair. Host, server-reflexive (STUN)
// and relayed (TURN, UDP) candidates are gathered and trickled.
//
// Everything runs on `queue`; callbacks are delivered on it.

struct IceServers: Sendable {
    var stun: (host: String, port: UInt16)?
    var turn: TurnServerConfig?
    var preferIPv4 = true
    /// Test hook: gather 127.0.0.1 only (loopback-only interop runs).
    var loopbackOnly = false
}

final class IceAgent {
    enum State: String { case idle, gathering, connecting, connected, failed, closed }
    enum Route: String { case unknown, direct, relay }

    let queue: DispatchQueue
    let localUfrag = IceAgent.iceString(4)
    let localPwd = IceAgent.iceString(22)
    private let tiebreaker = UInt64.random(in: 1...UInt64.max)
    private let servers: IceServers
    private let log = Logger(subsystem: "com.glucyscope.app", category: "ice")

    var onCandidate: ((String) -> Void)?
    var onGatheringDone: (() -> Void)?
    var onStateChange: ((State) -> Void)?
    var onData: (([UInt8]) -> Void)?

    private(set) var state: State = .idle { didSet { if state != oldValue { onStateChange?(state) } } }
    private(set) var route: Route = .unknown

    // Local side
    private enum Base: Hashable { case v4, v6, relay }
    private var socket4: UDPSocket?
    private var socket6: UDPSocket?
    private var localCandidates: [(base: Base, address: NetAddress, kind: String, priority: UInt32)] = []
    private var gatheringPending = 0
    private var gatheringReported = false

    // Remote side
    private var remoteUfrag = ""
    private var remotePwd = ""
    private var remoteCandidates: [NetAddress: UInt32] = [:]
    private var remoteGatheringDone = false

    // Checklist
    private final class Pair {
        let base: Base
        let remote: NetAddress
        var localPriority: UInt32
        var remotePriority: UInt32
        var state: PairState = .waiting
        var nominated = false
        var nominationRequested = false
        var transaction: [UInt8] = []
        var attempts = 0
        var nextSend: UInt64 = 0
        var lastResponse: UInt64 = 0
        init(base: Base, remote: NetAddress, localPriority: UInt32, remotePriority: UInt32) {
            self.base = base
            self.remote = remote
            self.localPriority = localPriority
            self.remotePriority = remotePriority
        }
        var priority: UInt64 {
            // We are controlled: G = remote, D = local.
            let g = UInt64(remotePriority), d = UInt64(localPriority)
            return (min(g, d) << 32) + 2 * max(g, d) + (g > d ? 1 : 0)
        }
    }
    private enum PairState { case waiting, inProgress, succeeded, failed }
    private var pairs: [Pair] = []
    private var triggered: [Pair] = []
    private var selected: Pair?
    private var lastCheckTime: UInt64 = 0
    private var lastConsentSend: UInt64 = 0
    private var connectedSince: UInt64 = 0

    // Transactions
    private enum Purpose {
        case server(Base, NetAddress, attempt: Int, sentAt: UInt64)
        case check(Pair)
        case consent(Pair)
    }
    private var transactions: [[UInt8]: Purpose] = [:]

    private var timer: DispatchSourceTimer?
    private var turn: TurnClient?

    init(queue: DispatchQueue, servers: IceServers) {
        self.queue = queue
        self.servers = servers
    }

    deinit { close() }

    // MARK: Public API (call on queue)

    /// libjuice-style description: credentials, current candidates, options.
    func localDescription() -> String {
        var sdp = "a=ice-ufrag:\(localUfrag)\r\na=ice-pwd:\(localPwd)\r\n"
        for (i, c) in localCandidates.enumerated() { sdp += candidateLine(c, index: i) + "\r\n" }
        sdp += gatheringReported ? "a=end-of-candidates\r\na=ice-options:ice2\r\n" : "a=ice-options:ice2,trickle\r\n"
        return sdp
    }

    @discardableResult
    func setRemoteDescription(_ sdp: String) -> Bool {
        var ufrag = "", pwd = ""
        // CRLF is a single Swift Character, so comparing against CR and LF
        // separately rejects libjuice's wire description.
        for raw in sdp.split(whereSeparator: \.isNewline) {
            let line = String(raw)
            if line.hasPrefix("a=ice-ufrag:") { ufrag = String(line.dropFirst(12)).trimmingCharacters(in: .whitespaces) }
            else if line.hasPrefix("a=ice-pwd:") { pwd = String(line.dropFirst(10)).trimmingCharacters(in: .whitespaces) }
            else if line.hasPrefix("a=end-of-candidates") { remoteGatheringDone = true }
            else if line.hasPrefix("a=candidate:") { addRemoteCandidate(line) }
        }
        guard !ufrag.isEmpty, !pwd.isEmpty else { return false }
        if !remoteUfrag.isEmpty { return remoteUfrag == ufrag && remotePwd == pwd }
        remoteUfrag = ufrag
        remotePwd = pwd
        if state == .idle { state = .connecting }
        return true
    }

    func addRemoteCandidate(_ line: String) {
        // a=candidate:<foundation> <component> <transport> <priority> <host> <port> typ <type> …
        let text = line.hasPrefix("a=") ? String(line.dropFirst(2)) : line
        let parts = text.dropFirst("candidate:".count).split(separator: " ").map(String.init)
        guard parts.count >= 7, parts[1] == "1", parts[2].uppercased() == "UDP",
              let priority = UInt32(parts[3]), let port = UInt16(parts[5]) else { return }
        for address in NetAddress.resolve(parts[4], port: port) {
            learnRemote(address, priority: priority)
        }
    }

    func setRemoteGatheringDone() { remoteGatheringDone = true }

    func gather() {
        guard state == .idle || state == .connecting else { return }
        if state == .idle { state = .gathering }
        startTimer()
        let interfaces = servers.loopbackOnly ? [(name: "lo0", address: NetAddress(ip: [127, 0, 0, 1], port: 0))]
                                              : UDPSocket.interfaceAddresses()
        if interfaces.contains(where: { $0.address.isIPv4 }) {
            socket4 = UDPSocket(ipv6: false, queue: queue)
            socket4?.onReceive = { [weak self] d, from in self?.receive(d, from: from, base: .v4) }
        }
        if !servers.loopbackOnly, !servers.preferIPv4 || interfaces.contains(where: { !$0.address.isIPv4 }) {
            socket6 = UDPSocket(ipv6: true, queue: queue)
            socket6?.onReceive = { [weak self] d, from in self?.receive(d, from: from, base: .v6) }
        }
        for (index, iface) in interfaces.enumerated() {
            let base: Base = iface.address.isIPv4 ? .v4 : .v6
            guard let port = (base == .v4 ? socket4 : socket6)?.localPort, port != 0 else { continue }
            let familyPref: UInt32 = iface.address.isIPv4 ? 0 : 1024
            let localPref = UInt32(65535) - familyPref - UInt32(min(index, 500))
            addLocal(base: base, address: NetAddress(ip: iface.address.ip, port: port), kind: "host",
                     priority: Self.priority(type: 126, local: localPref))
        }
        if let stun = servers.stun {
            for addr in NetAddress.resolve(stun.host, port: stun.port) {
                let base: Base = addr.isIPv4 ? .v4 : .v6
                guard (base == .v4 ? socket4 : socket6) != nil else { continue }
                gatheringPending += 1
                sendServerBinding(base: base, server: addr, attempt: 0)
            }
        }
        if let turnConfig = servers.turn, let server = NetAddress.resolve(turnConfig.host, port: turnConfig.port).first(where: { $0.isIPv4 }) ?? NetAddress.resolve(turnConfig.host, port: turnConfig.port).first {
            let base: Base = server.isIPv4 ? .v4 : .v6
            if let socket = base == .v4 ? socket4 : socket6 {
                gatheringPending += 1
                let client = TurnClient(server: server, config: turnConfig, socket: socket)
                client.onAllocated = { [weak self] relayed, mapped in
                    guard let self else { return }
                    if let mapped, !self.localCandidates.contains(where: { $0.address == mapped }) {
                        self.addLocal(base: base, address: mapped, kind: "srflx", priority: Self.priority(type: 100, local: 65535))
                    }
                    self.addLocal(base: .relay, address: relayed, kind: "relay", priority: Self.priority(type: 0, local: 65535))
                    self.gatheringStepDone()
                }
                client.onFailed = { [weak self] in self?.gatheringStepDone() }
                client.onPeerData = { [weak self] d, peer in self?.process(d, from: peer, base: .relay) }
                turn = client
                client.allocate()
                for remote in remoteCandidates.keys where remote.isIPv4 == relayIsIPv4 { client.permit(remote) }
            }
        }
        if gatheringPending == 0 { reportGatheringDone() }
    }

    @discardableResult
    func send(_ data: [UInt8]) -> Bool {
        guard let pair = selected ?? bestSucceeded() else { return false }
        return transmit(data, pair.base, pair.remote)
    }

    func close() {
        timer?.cancel()
        timer = nil
        socket4?.close()
        socket6?.close()
        socket4 = nil
        socket6 = nil
        turn?.close()
        turn = nil
        if state != .failed { state = .closed }
    }

    // MARK: Gathering

    private var relayIsIPv4: Bool { turn?.server.isIPv4 ?? true }

    private func addLocal(base: Base, address: NetAddress, kind: String, priority: UInt32) {
        guard !localCandidates.contains(where: { $0.address == address && $0.base == base }) else { return }
        localCandidates.append((base, address, kind, priority))
        onCandidate?(candidateLine(localCandidates.last!, index: localCandidates.count - 1))
        for (remote, remotePriority) in remoteCandidates { addPair(base: base, localPriority: priority, remote: remote, remotePriority: remotePriority) }
    }

    private func candidateLine(_ c: (base: Base, address: NetAddress, kind: String, priority: UInt32), index: Int) -> String {
        let suffix = c.kind == "host" ? "" : " raddr 0.0.0.0 rport 0"
        return "a=candidate:\(index + 1) 1 UDP \(c.priority) \(c.address.host) \(c.address.port) typ \(c.kind)\(suffix)"
    }

    private func gatheringStepDone() {
        gatheringPending = max(0, gatheringPending - 1)
        if gatheringPending == 0 { reportGatheringDone() }
    }

    private func reportGatheringDone() {
        guard !gatheringReported else { return }
        gatheringReported = true
        if state == .gathering { state = remoteUfrag.isEmpty ? .gathering : .connecting }
        onGatheringDone?()
    }

    private func sendServerBinding(base: Base, server: NetAddress, attempt: Int) {
        let msg = StunMessage(method: .binding, cls: .request)
        transactions[msg.transaction] = .server(base, server, attempt: attempt, sentAt: Self.now())
        rawSend(msg.encode(), base, server)
    }

    // MARK: Remote candidates and pairs

    private func learnRemote(_ address: NetAddress, priority: UInt32) {
        if let known = remoteCandidates[address], known >= priority { return }
        remoteCandidates[address] = priority
        for local in localCandidates { addPair(base: local.base, localPriority: local.priority, remote: address, remotePriority: priority) }
        turn?.permit(address)
    }

    @discardableResult
    private func addPair(base: Base, localPriority: UInt32, remote: NetAddress, remotePriority: UInt32) -> Pair? {
        let family = base == .relay ? relayIsIPv4 : base == .v4
        guard remote.isIPv4 == family else { return nil }
        // srflx shares its host's base: one pair per base/remote.
        if let existing = pairs.first(where: { $0.base == base && $0.remote == remote }) {
            existing.localPriority = max(existing.localPriority, localPriority)
            existing.remotePriority = max(existing.remotePriority, remotePriority)
            return existing
        }
        let pair = Pair(base: base, remote: remote, localPriority: localPriority, remotePriority: remotePriority)
        pairs.append(pair)
        pairs.sort { $0.priority > $1.priority }
        if state == .failed { state = .connecting }
        return pair
    }

    private func bestSucceeded() -> Pair? {
        pairs.filter { $0.state == .succeeded }.max { $0.priority < $1.priority }
    }

    // MARK: Receive path

    static var debug: ((String) -> Void)?

    private func receive(_ data: [UInt8], from: NetAddress, base: Base) {
        Self.debug?("recv \(data.count) from \(from) base \(base) stun=\(StunMessage.isStun(data))")
        if let turn, from == turn.server {
            turn.handle(data)
            return
        }
        process(data, from: from, base: base)
    }

    private func process(_ data: [UInt8], from: NetAddress, base: Base) {
        if StunMessage.isStun(data), let decoded = StunMessage.decode(data) {
            handleStun(data, decoded, from: from, base: base)
            return
        }
        guard remoteCandidates[from] != nil || pairs.contains(where: { $0.remote == from }) else { return }
        onData?(data)
    }

    private func handleStun(_ raw: [UInt8], _ decoded: StunMessage.Decoded, from: NetAddress, base: Base) {
        let msg = decoded.message
        switch msg.cls {
        case .request where msg.method == .binding:
            handleBindingRequest(raw, decoded, from: from, base: base)
        case .success, .error:
            guard let purpose = transactions.removeValue(forKey: msg.transaction) else { return }
            handleResponse(raw, decoded, purpose: purpose, from: from)
        default:
            break // indications (keepalives) need no answer
        }
    }

    private func handleBindingRequest(_ raw: [UInt8], _ decoded: StunMessage.Decoded, from: NetAddress, base: Base) {
        let msg = decoded.message
        guard let username = msg.string(.username) else { return }
        let parts = username.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, parts[0] == localUfrag, remoteUfrag.isEmpty || parts[1] == remoteUfrag,
              StunMessage.verifyIntegrity(raw, decoded: decoded, key: Array(localPwd.utf8)) else { return }

        var response = StunMessage(method: .binding, cls: .success, transaction: msg.transaction)
        response.add(.xorMappedAddress, xorAddress: from)
        rawSend(response.encode(integrityKey: Array(localPwd.utf8)), base, from)

        guard !remoteUfrag.isEmpty else { return }
        let priority = msg.u32(.priority) ?? Self.priority(type: 110, local: 65535)
        if remoteCandidates[from] == nil { learnRemote(from, priority: priority) }
        let localPriority = localCandidates.first { $0.base == base }?.priority ?? Self.priority(type: 126, local: 65535)
        guard let pair = pairs.first(where: { $0.base == base && $0.remote == from })
            ?? addPair(base: base, localPriority: localPriority, remote: from, remotePriority: priority) else { return }

        if msg.has(.useCandidate) && msg.has(.iceControlling) {
            if pair.state == .succeeded { nominate(pair) } else { pair.nominationRequested = true }
        }
        if pair.state != .succeeded && pair.state != .inProgress {
            pair.state = .waiting
            if !triggered.contains(where: { $0 === pair }) { triggered.append(pair) }
        }
    }

    private func handleResponse(_ raw: [UInt8], _ decoded: StunMessage.Decoded, purpose: Purpose, from: NetAddress) {
        let msg = decoded.message
        switch purpose {
        case .server(let base, _, _, _):
            if msg.cls == .success, let mapped = msg.mappedAddress(),
               !localCandidates.contains(where: { $0.address == mapped }) {
                addLocal(base: base, address: mapped, kind: "srflx", priority: Self.priority(type: 100, local: 65535))
            }
            gatheringStepDone()
        case .check(let pair), .consent(let pair):
            guard from == pair.remote, StunMessage.verifyIntegrity(raw, decoded: decoded, key: Array(remotePwd.utf8)) else { return }
            if msg.cls == .error {
                if case .check = purpose { pair.state = .failed }
                return
            }
            pair.lastResponse = Self.now()
            if case .check = purpose {
                pair.state = .succeeded
                pair.attempts = 0
                if pair.nominationRequested { nominate(pair) }
                if selected == nil { becomeConnected() }
            }
        }
    }

    private func nominate(_ pair: Pair) {
        pair.nominated = true
        if selected !== pair {
            selected = pair
            route = pair.base == .relay ? .relay : .direct
            log.info("ICE nominated \(pair.remote.description, privacy: .public) via \(self.route.rawValue, privacy: .public)")
        }
        becomeConnected()
    }

    private func becomeConnected() {
        if selected == nil, let best = bestSucceeded() {
            route = best.base == .relay ? .relay : .direct
        }
        if state != .connected {
            connectedSince = Self.now()
            state = .connected
        }
    }

    // MARK: Timer: checks, retransmissions, consent, TURN upkeep

    private func startTimer() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20))
        t.setEventHandler { [weak self] in self?.tick() }
        timer = t
        t.resume()
    }

    private func tick() {
        let now = Self.now()
        turn?.tick(now: now)

        // STUN server retransmissions (500 ms doubling, 5 attempts)
        for (tid, purpose) in transactions {
            if case .server(let base, let server, let attempt, let sentAt) = purpose,
               now - sentAt > UInt64(500 << attempt) {
                transactions.removeValue(forKey: tid)
                if attempt < 4 { sendServerBinding(base: base, server: server, attempt: attempt + 1) }
                else { gatheringStepDone() }
            }
        }

        guard !remoteUfrag.isEmpty else { return }

        // Connectivity checks: triggered first, then ordinary, paced at 20 ms.
        if now - lastCheckTime >= 20 {
            var next: Pair?
            while next == nil, !triggered.isEmpty {
                let p = triggered.removeFirst()
                if p.state == .waiting { next = p }
            }
            if next == nil {
                next = pairs.first { $0.state == .waiting }
                    ?? pairs.first { $0.state == .inProgress && now >= $0.nextSend }
            }
            if let pair = next {
                sendCheck(pair, now: now)
                lastCheckTime = now
            }
        }

        // Consent freshness on the selected pair (libjuice checks every 4–6 s,
        // fails after 30 s without an answer).
        if state == .connected, let pair = selected ?? bestSucceeded() {
            if now - lastConsentSend > 5_000 {
                lastConsentSend = now
                let msg = checkMessage(pair, nominate: false)
                transactions[msg.transaction] = .consent(pair)
                rawSend(msg.encode(integrityKey: Array(remotePwd.utf8)), pair.base, pair.remote)
            }
            let reference = max(pair.lastResponse, connectedSince)
            if now - reference > 30_000 {
                log.error("ICE consent expired for \(pair.remote.description, privacy: .public)")
                pair.state = .failed
                if selected === pair { selected = nil }
                if bestSucceeded() == nil { state = .failed } else { becomeConnected() }
            }
        } else if state == .connecting, gatheringReported, remoteGatheringDone,
                  !pairs.isEmpty, pairs.allSatisfy({ $0.state == .failed }) {
            state = .failed
        }
    }

    private func sendCheck(_ pair: Pair, now: UInt64) {
        if pair.state == .waiting {
            pair.state = .inProgress
            pair.attempts = 0
        }
        if pair.attempts >= 7 {
            pair.state = .failed
            return
        }
        let msg = checkMessage(pair, nominate: false)
        if !pair.transaction.isEmpty { transactions.removeValue(forKey: pair.transaction) }
        pair.transaction = msg.transaction
        transactions[msg.transaction] = .check(pair)
        rawSend(msg.encode(integrityKey: Array(remotePwd.utf8)), pair.base, pair.remote)
        pair.nextSend = now + UInt64(500 << min(pair.attempts, 4))
        pair.attempts += 1
    }

    private func checkMessage(_ pair: Pair, nominate: Bool) -> StunMessage {
        var msg = StunMessage(method: .binding, cls: .request)
        msg.add(.username, string: "\(remoteUfrag):\(localUfrag)")
        msg.add(.priority, u32: Self.priority(type: 110, local: UInt32(pair.localPriority >> 8 & 0xFFFF)))
        msg.add(.iceControlled, u64: tiebreaker)
        return msg
    }

    // MARK: Sending

    private func transmit(_ data: [UInt8], _ base: Base, _ to: NetAddress) -> Bool {
        rawSend(data, base, to)
    }

    @discardableResult
    private func rawSend(_ data: [UInt8], _ base: Base, _ to: NetAddress) -> Bool {
        Self.debug?("send \(data.count) to \(to) base \(base)")
        switch base {
        case .v4: return socket4?.send(data, to: to) ?? false
        case .v6: return socket6?.send(data, to: to) ?? false
        case .relay: return turn?.send(data, to: to) ?? false
        }
    }

    // MARK: Helpers

    static func priority(type: UInt32, local: UInt32) -> UInt32 {
        (type << 24) | ((local & 0xFFFF) << 8) | (256 - 1)
    }

    static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }

    static func iceString(_ length: Int) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
        return String(MirrorWire.randomBytes(length).map { alphabet[Int($0) % alphabet.count] })
    }
}

// MARK: - TURN client (RFC 8656 over UDP, long-term credentials)

final class TurnClient {
    let server: NetAddress
    private let config: TurnServerConfig
    private let socket: UDPSocket
    private var realm = ""
    private var nonce: [UInt8] = []
    private var key: [UInt8] = []
    private var relayed: NetAddress?
    private var lifetime: UInt64 = 600
    private var allocatedAt: UInt64 = 0
    private var permissions: [[UInt8]: UInt64] = [:]   // peer IP -> granted at
    private var pending: [[UInt8]: (StunMessage, sentAt: UInt64, attempt: Int)] = [:]
    private var failed = false

    var onAllocated: ((NetAddress, NetAddress?) -> Void)?
    var onFailed: (() -> Void)?
    var onPeerData: (([UInt8], NetAddress) -> Void)?

    init(server: NetAddress, config: TurnServerConfig, socket: UDPSocket) {
        self.server = server
        self.config = config
        self.socket = socket
    }

    func allocate() {
        var msg = StunMessage(method: .allocate, cls: .request)
        msg.add(.requestedTransport, [17, 0, 0, 0])
        request(msg)
    }

    func permit(_ peer: NetAddress) {
        guard peer.isIPv4 == server.isIPv4, permissions[peer.ip] == nil else { return }
        if relayed == nil {
            permissions[peer.ip] = 0   // granted once the allocation exists
        } else {
            sendPermission(peer.ip)
        }
    }

    func send(_ data: [UInt8], to peer: NetAddress) -> Bool {
        guard relayed != nil else { return false }
        if permissions[peer.ip] == nil { permit(peer) }
        var msg = StunMessage(method: .send, cls: .indication)
        msg.add(.xorPeerAddress, xorAddress: peer)
        msg.add(.data, data)
        return socket.send(msg.encode(fingerprint: false), to: server)
    }

    func close() {
        guard relayed != nil else { return }
        var msg = StunMessage(method: .refresh, cls: .request)
        msg.add(.lifetime, u32: 0)
        socket.send(authenticated(msg), to: server)
        relayed = nil
    }

    func tick(now: UInt64) {
        for (tid, entry) in pending where now - entry.sentAt > UInt64(500 << entry.attempt) {
            if entry.attempt >= 5 {
                pending.removeValue(forKey: tid)
                if entry.0.method == .allocate { fail() }
                continue
            }
            pending[tid] = (entry.0, now, entry.attempt + 1)
            socket.send(realm.isEmpty ? entry.0.encode() : authenticated(entry.0), to: server)
        }
        guard relayed != nil else { return }
        if now - allocatedAt > (lifetime - 60) * 1000 {
            allocatedAt = now
            var msg = StunMessage(method: .refresh, cls: .request)
            msg.add(.lifetime, u32: 600)
            request(msg)
        }
        for (ip, granted) in permissions where granted > 0 && now - granted > 240_000 {
            sendPermission(ip)
        }
    }

    func handle(_ data: [UInt8]) {
        // ChannelData (0x40–0x7F) is not used (no ChannelBind) but tolerated.
        if let first = data.first, (0x40...0x7F).contains(first) { return }
        guard let decoded = StunMessage.decode(data) else { return }
        let msg = decoded.message
        if msg.method == .data, msg.cls == .indication {
            if let peer = msg.xorAddress(.xorPeerAddress), let payload = msg.value(.data) { onPeerData?(payload, peer) }
            return
        }
        guard let (sent, _, _) = pending.removeValue(forKey: msg.transaction) else { return }
        if msg.cls == .error {
            let code = msg.errorCode ?? 0
            if code == 401 || code == 438, let r = msg.string(.realm) ?? (realm.isEmpty ? nil : realm), let n = msg.value(.nonce) {
                let first = realm.isEmpty
                realm = r
                nonce = n
                key = StunMessage.longTermKey(username: config.username, realm: realm, password: config.password)
                if first || code == 438 { request(sent) } else if sent.method == .allocate { fail() }
            } else if sent.method == .allocate {
                fail()
            }
            return
        }
        switch sent.method {
        case .allocate:
            guard let relay = msg.xorAddress(.xorRelayedAddress) else { fail(); return }
            relayed = relay
            lifetime = UInt64(msg.u32(.lifetime) ?? 600)
            allocatedAt = IceAgent.now()
            onAllocated?(relay, msg.xorAddress(.xorMappedAddress))
            for ip in permissions.keys { sendPermission(ip) }
        case .createPermission:
            if let peer = sent.xorAddress(.xorPeerAddress) { permissions[peer.ip] = IceAgent.now() }
        default:
            break
        }
    }

    private func sendPermission(_ ip: [UInt8]) {
        var msg = StunMessage(method: .createPermission, cls: .request)
        msg.add(.xorPeerAddress, xorAddress: NetAddress(ip: ip, port: 0))
        permissions[ip] = permissions[ip] ?? 0
        request(msg)
    }

    private func request(_ template: StunMessage) {
        var msg = template
        msg.transaction = MirrorWire.randomBytes(12)
        // Re-encode attributes that depend on the transaction (XOR addresses).
        if let peer = template.xorAddress(.xorPeerAddress) {
            msg.attributes.removeAll { $0.type == StunAttr.xorPeerAddress.rawValue }
            msg.add(.xorPeerAddress, xorAddress: peer)
        }
        pending[msg.transaction] = (msg, IceAgent.now(), 0)
        socket.send(realm.isEmpty ? msg.encode() : authenticated(msg), to: server)
    }

    private func authenticated(_ template: StunMessage) -> [UInt8] {
        var msg = template
        msg.attributes.removeAll { [StunAttr.username, .realm, .nonce].map(\.rawValue).contains($0.type) }
        msg.add(.username, string: config.username)
        msg.add(.realm, string: realm)
        msg.add(.nonce, nonce)
        return msg.encode(integrityKey: key)
    }

    private func fail() {
        guard !failed, relayed == nil else { return }
        failed = true
        onFailed?()
    }
}
