import Foundation

// MARK: - Non-blocking UDP socket driven by a DispatchSource on a given queue

final class UDPSocket {
    let fd: Int32
    let isIPv6: Bool
    private(set) var localPort: UInt16 = 0
    private var source: DispatchSourceRead?
    var onReceive: (([UInt8], NetAddress) -> Void)?

    init?(ipv6: Bool, port: UInt16 = 0, queue: DispatchQueue, reuse: Bool = false, broadcast: Bool = false) {
        fd = socket(ipv6 ? AF_INET6 : AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        isIPv6 = ipv6
        var on: Int32 = 1
        if reuse {
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &on, socklen_t(MemoryLayout<Int32>.size))
        }
        if broadcast { setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size)) }
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        if ipv6 { setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &on, socklen_t(MemoryLayout<Int32>.size)) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let any = NetAddress(ip: [UInt8](repeating: 0, count: ipv6 ? 16 : 4), port: port)
        let bound = any.withSockaddr { bind(fd, $0, $1) }
        guard bound == 0 else { Darwin.close(fd); return nil }
        var storage = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        _ = withUnsafeMutablePointer(to: &storage) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        localPort = NetAddress(storage: storage)?.port ?? 0
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in self?.drain() }
        src.setCancelHandler { [fd] in Darwin.close(fd) }
        source = src
        src.resume()
    }

    deinit { close() }

    func close() {
        source?.cancel()
        source = nil
    }

    @discardableResult
    func send(_ bytes: [UInt8], to address: NetAddress) -> Bool {
        guard address.isIPv4 != isIPv6 else { return false }
        let n = bytes.withUnsafeBytes { raw in
            address.withSockaddr { sendto(fd, raw.baseAddress, bytes.count, 0, $0, $1) }
        }
        if n != bytes.count { IceAgent.debug?("sendto \(address) failed errno=\(errno) \(String(cString: strerror(errno)))") }
        return n == bytes.count
    }

    private func drain() {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            var storage = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let n = buffer.withUnsafeMutableBytes { raw in
                withUnsafeMutablePointer(to: &storage) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, raw.baseAddress, raw.count, 0, $0, &len) }
                }
            }
            guard n > 0 else { return }
            if let from = NetAddress(storage: storage) {
                onReceive?(Array(buffer.prefix(n)), from)
            }
        }
    }

    /// Interface addresses usable as ICE host candidates.
    static func interfaceAddresses() -> [(name: String, address: NetAddress)] {
        var result: [(String, NetAddress)] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var cursor = list
        while let ifa = cursor {
            defer { cursor = ifa.pointee.ifa_next }
            let flags = Int32(ifa.pointee.ifa_flags)
            guard let sa = ifa.pointee.ifa_addr, flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            let name = String(cString: ifa.pointee.ifa_name)
            if name.hasPrefix("awdl") || name.hasPrefix("llw") || name.hasPrefix("anpi") { continue }
            let family = Int32(sa.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            var storage = sockaddr_storage()
            memcpy(&storage, sa, Int(sa.pointee.sa_len))
            guard let addr = NetAddress(storage: storage), !addr.isLinkLocalV6, !addr.isLoopback else { continue }
            if !result.contains(where: { $0.1.ip == addr.ip }) { result.append((name, addr)) }
        }
        return result
    }
}
