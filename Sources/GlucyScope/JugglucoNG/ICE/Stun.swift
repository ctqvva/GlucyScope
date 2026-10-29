import CryptoKit
import Foundation

// MARK: - Network address (IPv4 / IPv6 + port)

struct NetAddress: Hashable, Sendable, CustomStringConvertible {
    var ip: [UInt8]      // 4 or 16 bytes
    var port: UInt16

    var isIPv4: Bool { ip.count == 4 }

    init(ip: [UInt8], port: UInt16) {
        self.ip = ip
        self.port = port
    }

    init?(host: String, port: UInt16) {
        var v4 = in_addr()
        var v6 = in6_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            ip = withUnsafeBytes(of: &v4) { Array($0) }
        } else if inet_pton(AF_INET6, host, &v6) == 1 {
            ip = withUnsafeBytes(of: &v6) { Array($0) }
        } else {
            return nil
        }
        self.port = port
    }

    init?(storage: sockaddr_storage) {
        var storage = storage
        switch Int32(storage.ss_family) {
        case AF_INET:
            let sin = withUnsafeBytes(of: &storage) { $0.load(as: sockaddr_in.self) }
            var a = sin.sin_addr
            ip = withUnsafeBytes(of: &a) { Array($0) }
            port = UInt16(bigEndian: sin.sin_port)
        case AF_INET6:
            let sin6 = withUnsafeBytes(of: &storage) { $0.load(as: sockaddr_in6.self) }
            var a = sin6.sin6_addr
            ip = withUnsafeBytes(of: &a) { Array($0) }
            port = UInt16(bigEndian: sin6.sin6_port)
        default:
            return nil
        }
    }

    var host: String {
        var buffer = [CChar](repeating: 0, count: 64)
        var bytes = ip
        _ = bytes.withUnsafeMutableBytes { raw in
            inet_ntop(isIPv4 ? AF_INET : AF_INET6, raw.baseAddress, &buffer, socklen_t(buffer.count))
        }
        return String(cString: buffer)
    }

    var description: String { isIPv4 ? "\(host):\(port)" : "[\(host)]:\(port)" }

    var isLinkLocalV6: Bool { !isIPv4 && ip[0] == 0xFE && (ip[1] & 0xC0) == 0x80 }
    var isLoopback: Bool { isIPv4 ? ip[0] == 127 : ip == [UInt8](repeating: 0, count: 15) + [1] }
    var isPrivateV4: Bool {
        guard isIPv4 else { return false }
        return ip[0] == 10 || (ip[0] == 172 && (16...31).contains(ip[1])) || (ip[0] == 192 && ip[1] == 168)
    }

    func withSockaddr<T>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        if isIPv4 {
            var sin = sockaddr_in()
            sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sin.sin_family = sa_family_t(AF_INET)
            sin.sin_port = port.bigEndian
            withUnsafeMutableBytes(of: &sin.sin_addr) { $0.copyBytes(from: ip) }
            return withUnsafePointer(to: &sin) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        }
        var sin6 = sockaddr_in6()
        sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        sin6.sin6_family = sa_family_t(AF_INET6)
        sin6.sin6_port = port.bigEndian
        withUnsafeMutableBytes(of: &sin6.sin6_addr) { $0.copyBytes(from: ip) }
        return withUnsafePointer(to: &sin6) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
    }

    /// Resolves a host name (or literal) to addresses, IPv4 first.
    static func resolve(_ host: String, port: UInt16) -> [NetAddress] {
        if let literal = NetAddress(host: host, port: port) { return [literal] }
        var hints = addrinfo()
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_family = AF_UNSPEC
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &result) == 0 else { return [] }
        defer { freeaddrinfo(result) }
        var out: [NetAddress] = []
        var cursor = result
        while let ai = cursor {
            var storage = sockaddr_storage()
            memcpy(&storage, ai.pointee.ai_addr, Int(ai.pointee.ai_addrlen))
            if let a = NetAddress(storage: storage), !out.contains(a) { out.append(a) }
            cursor = ai.pointee.ai_next
        }
        return out.sorted { $0.isIPv4 && !$1.isIPv4 }
    }
}

// MARK: - STUN message (RFC 8489, ICE RFC 8445, TURN RFC 8656)

enum StunMethod: UInt16 {
    case binding = 0x001, allocate = 0x003, refresh = 0x004, send = 0x006, data = 0x007
    case createPermission = 0x008, channelBind = 0x009
}

enum StunClass: UInt16 {
    case request = 0, indication = 1, success = 2, error = 3
}

enum StunAttr: UInt16 {
    case mappedAddress = 0x0001, username = 0x0006, messageIntegrity = 0x0008, errorCode = 0x0009
    case channelNumber = 0x000C, lifetime = 0x000D, xorPeerAddress = 0x0012, data = 0x0013
    case realm = 0x0014, nonce = 0x0015, xorRelayedAddress = 0x0016, requestedTransport = 0x0019
    case xorMappedAddress = 0x0020, priority = 0x0024, useCandidate = 0x0025
    case software = 0x8022, fingerprint = 0x8028, iceControlled = 0x8029, iceControlling = 0x802A
}

struct StunMessage {
    static let magicCookie: UInt32 = 0x2112_A442
    static let cookieBytes: [UInt8] = [0x21, 0x12, 0xA4, 0x42]

    var method: StunMethod
    var cls: StunClass
    var transaction: [UInt8]
    var attributes: [(type: UInt16, value: [UInt8])] = []

    init(method: StunMethod, cls: StunClass, transaction: [UInt8] = MirrorWire.randomBytes(12)) {
        self.method = method
        self.cls = cls
        self.transaction = transaction
    }

    static func isStun(_ d: [UInt8]) -> Bool {
        d.count >= 20 && d[0] & 0xC0 == 0 && Array(d[4..<8]) == cookieBytes
            && Int(UInt16(d[2]) << 8 | UInt16(d[3])) == d.count - 20 && (d.count - 20) % 4 == 0
    }

    // MARK: Attribute helpers

    mutating func add(_ type: StunAttr, _ value: [UInt8]) { attributes.append((type.rawValue, value)) }

    mutating func add(_ type: StunAttr, u32 value: UInt32) { add(type, Self.be32(value)) }

    mutating func add(_ type: StunAttr, u64 value: UInt64) { add(type, Self.be32(UInt32(value >> 32)) + Self.be32(UInt32(value & 0xFFFF_FFFF))) }

    mutating func add(_ type: StunAttr, string: String) { add(type, Array(string.utf8)) }

    mutating func add(_ type: StunAttr, xorAddress a: NetAddress) { add(type, encodeXor(a)) }

    func value(_ type: StunAttr) -> [UInt8]? { attributes.first { $0.type == type.rawValue }?.value }

    func has(_ type: StunAttr) -> Bool { value(type) != nil }

    func string(_ type: StunAttr) -> String? { value(type).map { String(decoding: $0, as: UTF8.self) } }

    func u32(_ type: StunAttr) -> UInt32? {
        guard let v = value(type), v.count >= 4 else { return nil }
        return UInt32(v[0]) << 24 | UInt32(v[1]) << 16 | UInt32(v[2]) << 8 | UInt32(v[3])
    }

    func u64(_ type: StunAttr) -> UInt64? {
        guard let v = value(type), v.count >= 8 else { return nil }
        return v.prefix(8).reduce(0) { $0 << 8 | UInt64($1) }
    }

    func xorAddress(_ type: StunAttr) -> NetAddress? {
        guard let v = value(type), v.count >= 8 else { return nil }
        let port = (UInt16(v[2]) << 8 | UInt16(v[3])) ^ 0x2112
        let mask = Self.cookieBytes + transaction
        if v[1] == 0x01 {
            return NetAddress(ip: (0..<4).map { v[4 + $0] ^ mask[$0] }, port: port)
        }
        guard v[1] == 0x02, v.count >= 20 else { return nil }
        return NetAddress(ip: (0..<16).map { v[4 + $0] ^ mask[$0] }, port: port)
    }

    func mappedAddress() -> NetAddress? {
        if let x = xorAddress(.xorMappedAddress) { return x }
        guard let v = value(.mappedAddress), v.count >= 8 else { return nil }
        let port = UInt16(v[2]) << 8 | UInt16(v[3])
        return NetAddress(ip: Array(v[4..<(v[1] == 1 ? 8 : 20)]), port: port)
    }

    var errorCode: Int? {
        guard let v = value(.errorCode), v.count >= 4 else { return nil }
        return Int(v[2] & 0x07) * 100 + Int(v[3])
    }

    private func encodeXor(_ a: NetAddress) -> [UInt8] {
        let mask = Self.cookieBytes + transaction
        var v: [UInt8] = [0, a.isIPv4 ? 0x01 : 0x02]
        v += Self.be16(a.port ^ 0x2112)
        v += a.ip.enumerated().map { $0.element ^ mask[$0.offset] }
        return v
    }

    // MARK: Encoding

    /// Encodes with optional MESSAGE-INTEGRITY (HMAC-SHA1 with `key`) and FINGERPRINT.
    func encode(integrityKey: [UInt8]? = nil, fingerprint: Bool = true) -> [UInt8] {
        var body: [UInt8] = []
        for attr in attributes { body += Self.attribute(attr.type, attr.value) }
        var out = header(length: body.count) + body
        if let key = integrityKey {
            let lengthWithMI = body.count + 24
            Self.setLength(&out, lengthWithMI)
            let mac = Array(HMAC<Insecure.SHA1>.authenticationCode(for: out, using: SymmetricKey(data: key)))
            out += Self.attribute(StunAttr.messageIntegrity.rawValue, mac)
        }
        if fingerprint {
            Self.setLength(&out, out.count - 20 + 8)
            let crc = CRC32.checksum(out) ^ 0x5354_554E
            out += Self.attribute(StunAttr.fingerprint.rawValue, Self.be32(crc))
        }
        Self.setLength(&out, out.count - 20)
        return out
    }

    private func header(length: Int) -> [UInt8] {
        let m = method.rawValue, c = cls.rawValue
        let type = (m & 0x000F) | ((m & 0x0070) << 1) | ((m & 0x0F80) << 2) | ((c & 1) << 4) | ((c & 2) << 7)
        return Self.be16(type) + Self.be16(UInt16(length)) + Self.cookieBytes + transaction
    }

    // MARK: Decoding

    struct Decoded {
        var message: StunMessage
        /// Offset of MESSAGE-INTEGRITY attribute header, for verification.
        var integrityOffset: Int?
    }

    static func decode(_ d: [UInt8]) -> Decoded? {
        guard isStun(d) else { return nil }
        let type = UInt16(d[0]) << 8 | UInt16(d[1])
        let m = (type & 0x000F) | ((type & 0x00E0) >> 1) | ((type & 0x3E00) >> 2)
        let c = ((type & 0x0010) >> 4) | ((type & 0x0100) >> 7)
        guard let method = StunMethod(rawValue: m), let cls = StunClass(rawValue: c) else { return nil }
        var msg = StunMessage(method: method, cls: cls, transaction: Array(d[8..<20]))
        var at = 20
        var integrity: Int?
        while at + 4 <= d.count {
            let t = UInt16(d[at]) << 8 | UInt16(d[at + 1])
            let len = Int(UInt16(d[at + 2]) << 8 | UInt16(d[at + 3]))
            guard at + 4 + len <= d.count else { return nil }
            if t == StunAttr.messageIntegrity.rawValue { integrity = at }
            msg.attributes.append((t, Array(d[(at + 4)..<(at + 4 + len)])))
            at += 4 + ((len + 3) & ~3)
        }
        return Decoded(message: msg, integrityOffset: integrity)
    }

    /// Verifies MESSAGE-INTEGRITY over the raw datagram.
    static func verifyIntegrity(_ d: [UInt8], decoded: Decoded, key: [UInt8]) -> Bool {
        guard let at = decoded.integrityOffset, at + 24 <= d.count else { return false }
        var prefix = Array(d[0..<at])
        setLength(&prefix, at - 20 + 24)
        let mac = Array(HMAC<Insecure.SHA1>.authenticationCode(for: prefix, using: SymmetricKey(data: key)))
        return mac == Array(d[(at + 4)..<(at + 24)])
    }

    // MARK: Byte helpers

    static func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }

    static func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }

    private static func attribute(_ type: UInt16, _ value: [UInt8]) -> [UInt8] {
        var a = be16(type) + be16(UInt16(value.count)) + value
        while a.count % 4 != 0 { a.append(0) }
        return a
    }

    private static func setLength(_ d: inout [UInt8], _ length: Int) {
        d[2] = UInt8((length >> 8) & 0xFF)
        d[3] = UInt8(length & 0xFF)
    }

    /// TURN long-term credential key: MD5(username:realm:password).
    static func longTermKey(username: String, realm: String, password: String) -> [UInt8] {
        Array(Insecure.MD5.hash(data: Data("\(username):\(realm):\(password)".utf8)))
    }
}
