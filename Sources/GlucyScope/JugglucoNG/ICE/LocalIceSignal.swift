import Foundation

// MARK: - JugglucoNG LAN ICE signaling (net/ICE/LocalICESignal.cpp)
//
// Replaces the rendezvous server when both devices share a network: UDP
// broadcast on port 20000 + crc32(label) % 10000 and IPv6 multicast group
// ff12::8000:0000|crc32(label). Packets are authenticated with the pairing key:
//   "JNGI" 1 0 | nonce[16] | u16be plainLength | ASCON-128a(plain) | tag[16]
//   (associated data = the first 24 bytes)
// plain = type u8, side u8, u16be labelLength, u16be dataLength,
//         generation[32 hex], echo[32 hex or zeros], label, data
// Side 0 (the phone) owns the offer; we (side 1) answer on the transport that
// delivered it.

final class LocalIceSignal {
    enum MessageType: UInt8 { case hello = 1, description, candidate, gatheringDone, promotionProbe, promotionAck }

    private static let magic: [UInt8] = [UInt8(ascii: "J"), UInt8(ascii: "N"), UInt8(ascii: "G"), UInt8(ascii: "I"), 1, 0]
    private static let tokenLength = 32
    private static let plainHeaderLength = 2 + 2 + 2 + 32 + 32

    let label: String
    let side: Bool
    let key: [UInt8]
    let generation: String
    let port: UInt16
    private let queue: DispatchQueue
    private var socket4: UDPSocket?
    private var socket6: UDPSocket?
    private var joinedInterfaces: [UInt32] = []
    private var timer: DispatchSourceTimer?
    private var stopped = false

    private(set) var peerGeneration = ""
    private(set) var authenticatedPeer = false
    private var connected = false
    private var nextSnapshot = Date.distantPast
    private var localDescription = ""
    private var localCandidates: [String] = []
    private var localGatheringDone = false
    private var acceptedRemoteCredentials: [String]?
    private var appliedPeerGeneration = ""
    private var pendingCandidates: [String] = []
    private var pendingDone = false
    private var seenNonces: [[UInt8]] = []

    var onDescription: ((String) -> Bool)?
    var onCandidate: ((String) -> Void)?
    var onGatheringDone: (() -> Void)?
    var onPeerGenerationChanged: (() -> Void)?

    init(label: String, side: Bool, key: [UInt8], generation: String, queue: DispatchQueue) {
        self.label = label
        self.side = side
        self.key = key
        self.generation = generation
        self.queue = queue
        self.port = UInt16(20000 + CRC32.checksum(label.utf8) % 10000)
    }

    @discardableResult
    func start() -> Bool {
        socket4 = UDPSocket(ipv6: false, port: port, queue: queue, reuse: true, broadcast: true)
        socket4?.onReceive = { [weak self] d, _ in self?.handle(d) }
        socket6 = UDPSocket(ipv6: true, port: port, queue: queue, reuse: true)
        socket6?.onReceive = { [weak self] d, _ in self?.handle(d) }
        if let fd = socket6?.fd {
            var hops: Int32 = 1
            setsockopt(fd, IPPROTO_IPV6, IPV6_MULTICAST_HOPS, &hops, socklen_t(MemoryLayout<Int32>.size))
        }
        refreshMemberships()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(250))
        var tick = 0
        t.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            tick += 1
            if tick % 8 == 0 { self.refreshMemberships() }
            if !self.connected { self.sendSnapshot(echo: nil, kind: .retry) }
        }
        timer = t
        t.resume()
        return socket4 != nil || socket6 != nil
    }

    func stop() {
        stopped = true
        timer?.cancel()
        timer = nil
        socket4?.close()
        socket6?.close()
        socket4 = nil
        socket6 = nil
    }

    func publishDescription(_ sdp: String) {
        localDescription = sdp
        send(.description, sdp)
    }

    func publishCandidate(_ line: String) {
        if !localCandidates.contains(line) { localCandidates.append(line) }
        send(.candidate, line)
    }

    func publishGatheringDone() {
        localGatheringDone = true
        send(.gatheringDone)
    }

    func setAcceptedRemoteDescription(_ sdp: String) { acceptedRemoteCredentials = Self.credentials(sdp) }

    func markConnected() { connected = true }

    // MARK: Packets

    private enum SnapshotKind { case handshake, retry, reply }

    private func sendSnapshot(echo: String?, kind: SnapshotKind) {
        let now = Date()
        if kind != .handshake && now < nextSnapshot { return }
        nextSnapshot = now.addingTimeInterval(1)
        if kind != .reply { send(.hello, echo: echo) }
        if !localDescription.isEmpty { send(.description, localDescription, echo: echo) }
        for c in localCandidates { send(.candidate, c, echo: echo) }
        if localGatheringDone { send(.gatheringDone, echo: echo) }
    }

    private func send(_ type: MessageType, _ data: String = "", echo explicitEcho: String? = nil) {
        guard !stopped else { return }
        let echo = explicitEcho ?? peerGeneration
        let labelBytes = Array(label.utf8)
        let dataBytes = Array(data.utf8)
        var plain: [UInt8] = [type.rawValue, side ? 1 : 0]
        plain += StunMessage.be16(UInt16(labelBytes.count)) + StunMessage.be16(UInt16(dataBytes.count))
        plain += Array(generation.utf8)
        plain += Self.isToken(echo) ? Array(echo.utf8) : [UInt8](repeating: 0, count: Self.tokenLength)
        plain += labelBytes + dataBytes
        let nonce = MirrorWire.randomBytes(16)
        let header = Self.magic + nonce + StunMessage.be16(UInt16(plain.count))
        let (ct, tag) = Ascon128a.seal(key: key, nonce: nonce, associatedData: header, plaintext: plain)
        let packet = header + ct + tag
        for destination in broadcastDestinations() {
            for _ in 0..<2 { socket4?.send(packet, to: destination) }
        }
        if let fd = socket6?.fd {
            for index in joinedInterfaces {
                var dest = sockaddr_in6()
                dest.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
                dest.sin6_family = sa_family_t(AF_INET6)
                dest.sin6_port = port.bigEndian
                dest.sin6_addr = multicastGroup()
                dest.sin6_scope_id = index
                for _ in 0..<2 {
                    _ = packet.withUnsafeBytes { raw in
                        withUnsafePointer(to: &dest) {
                            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                sendto(fd, raw.baseAddress, packet.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                            }
                        }
                    }
                }
            }
        }
    }

    func handle(_ packet: [UInt8]) {
        let headerLength = Self.magic.count + 16 + 2
        guard packet.count >= headerLength + 16, Array(packet.prefix(6)) == Self.magic else { return }
        let nonce = Array(packet[6..<22])
        let length = Int(UInt16(packet[22]) << 8 | UInt16(packet[23]))
        guard length >= Self.plainHeaderLength, packet.count == headerLength + length + 16 else { return }
        guard let plain = Ascon128a.open(key: key, nonce: nonce, associatedData: Array(packet.prefix(headerLength)),
                                         ciphertext: Array(packet[headerLength..<(headerLength + length)]),
                                         tag: Array(packet.suffix(16))) else { return }
        guard let type = MessageType(rawValue: plain[0]) else { return }
        let remoteSide = plain[1] != 0
        let labelLength = Int(UInt16(plain[2]) << 8 | UInt16(plain[3]))
        let dataLength = Int(UInt16(plain[4]) << 8 | UInt16(plain[5]))
        guard remoteSide != side, plain.count == Self.plainHeaderLength + labelLength + dataLength else { return }
        let peerGen = String(decoding: plain[6..<38], as: UTF8.self)
        let echo = String(decoding: plain[38..<70], as: UTF8.self)
        let receivedLabel = String(decoding: plain[70..<(70 + labelLength)], as: UTF8.self)
        let data = String(decoding: plain[(70 + labelLength)...], as: UTF8.self)
        guard receivedLabel == label, Self.isToken(peerGen) else { return }
        if seenNonces.contains(nonce) { return }
        seenNonces.append(nonce)
        if seenNonces.count > 64 { seenNonces.removeFirst() }

        let echoMatches = echo == generation
        var peerChanged = false
        var unconfirmedChange = false
        if peerGeneration.isEmpty { peerGeneration = peerGen }
        else if peerGeneration != peerGen && echoMatches { peerGeneration = peerGen; peerChanged = true }
        else if peerGeneration != peerGen { unconfirmedChange = true }
        let wasConfirmed = authenticatedPeer
        if echoMatches { authenticatedPeer = true }
        if peerChanged {
            if side {
                // A LAN token isn't bound to the credentials of an offer we
                // accepted via rendezvous. Even on LAN, discovery packets can
                // race SDP delivery. Only a different authenticated offer
                // below supersedes the active ICE generation.
                pendingCandidates.removeAll()
                pendingDone = false
            } else {
                sendSnapshot(echo: peerGen, kind: .handshake)
                return
            }
        }

        switch type {
        case .hello:
            if unconfirmedChange { send(.hello, echo: peerGen) }
            else { sendSnapshot(echo: peerGen, kind: echoMatches && wasConfirmed ? .reply : .handshake) }
            return
        case .promotionProbe:
            if Self.isToken(data) { send(.promotionAck, data, echo: peerGen) }
            return
        case .promotionAck:
            return
        default:
            break
        }
        guard echoMatches else { return }
        switch type {
        case .description:
            let incoming = Self.credentials(data)
            if side, let accepted = acceptedRemoteCredentials, let incoming, accepted != incoming {
                onPeerGenerationChanged?()
                return
            }
            guard appliedPeerGeneration != peerGen else { return }
            // A LAN winner may resume its trickle stream if a different
            // token proves it still owns the same ICE credentials. A
            // rendezvous winner must never start consuming LAN trickle.
            let sameLANOffer = !appliedPeerGeneration.isEmpty && incoming != nil && incoming == acceptedRemoteCredentials
            if sameLANOffer || onDescription?(data) == true {
                appliedPeerGeneration = peerGen
                pendingCandidates.forEach { onCandidate?($0) }
                pendingCandidates.removeAll()
                if pendingDone { onGatheringDone?() }
            }
        case .candidate:
            if appliedPeerGeneration == peerGen { onCandidate?(data) }
            else if !pendingCandidates.contains(data) { pendingCandidates.append(data) }
        case .gatheringDone:
            if appliedPeerGeneration == peerGen { onGatheringDone?() } else { pendingDone = true }
        default:
            break
        }
    }

    // MARK: Helpers

    private static func isToken(_ s: String) -> Bool {
        s.utf8.count == tokenLength && s.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    static func credentials(_ sdp: String) -> [String]? {
        var ufrag: String?, pwd: String?
        for line in sdp.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("a=ice-ufrag:") { ufrag = String(line.dropFirst(12)) }
            if line.hasPrefix("a=ice-pwd:") { pwd = String(line.dropFirst(10)) }
        }
        guard let ufrag, let pwd else { return nil }
        return [ufrag, pwd]
    }

    private func multicastGroup() -> in6_addr {
        var group = in6_addr()
        let id = (0x8000_0000 | CRC32.checksum(label.utf8)).bigEndian
        withUnsafeMutableBytes(of: &group) { raw in
            raw[0] = 0xFF
            raw[1] = 0x12
            withUnsafeBytes(of: id) { idBytes in
                for i in 0..<4 { raw[12 + i] = idBytes[i] }
            }
        }
        return group
    }

    private func refreshMemberships() {
        guard let fd = socket6?.fd else { return }
        var current: [UInt32] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&list) == 0 {
            var cursor = list
            while let ifa = cursor {
                let flags = Int32(ifa.pointee.ifa_flags)
                if let sa = ifa.pointee.ifa_addr, Int32(sa.pointee.sa_family) == AF_INET6,
                   flags & IFF_UP != 0, flags & IFF_MULTICAST != 0, flags & IFF_LOOPBACK == 0 {
                    let index = if_nametoindex(ifa.pointee.ifa_name)
                    if index != 0, !current.contains(index) { current.append(index) }
                }
                cursor = ifa.pointee.ifa_next
            }
            freeifaddrs(list)
        }
        var request = ipv6_mreq()
        request.ipv6mr_multiaddr = multicastGroup()
        for index in joinedInterfaces where !current.contains(index) {
            request.ipv6mr_interface = index
            setsockopt(fd, IPPROTO_IPV6, IPV6_LEAVE_GROUP, &request, socklen_t(MemoryLayout<ipv6_mreq>.size))
        }
        joinedInterfaces.removeAll { !current.contains($0) }
        for index in current where !joinedInterfaces.contains(index) {
            request.ipv6mr_interface = index
            if setsockopt(fd, IPPROTO_IPV6, IPV6_JOIN_GROUP, &request, socklen_t(MemoryLayout<ipv6_mreq>.size)) == 0 {
                joinedInterfaces.append(index)
            }
        }
    }

    private func broadcastDestinations() -> [NetAddress] {
        var out: [NetAddress] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var cursor = list
        while let ifa = cursor {
            defer { cursor = ifa.pointee.ifa_next }
            let flags = Int32(ifa.pointee.ifa_flags)
            guard let sa = ifa.pointee.ifa_addr, Int32(sa.pointee.sa_family) == AF_INET,
                  flags & IFF_UP != 0, flags & IFF_BROADCAST != 0, flags & IFF_LOOPBACK == 0,
                  let broadcast = ifa.pointee.ifa_dstaddr else { continue }
            var storage = sockaddr_storage()
            memcpy(&storage, broadcast, Int(broadcast.pointee.sa_len))
            if var address = NetAddress(storage: storage) {
                address.port = port
                if !out.contains(address) { out.append(address) }
            }
        }
        return out
    }
}
