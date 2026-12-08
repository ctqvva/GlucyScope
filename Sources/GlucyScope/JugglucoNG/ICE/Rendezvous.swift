import Foundation
import Network

// MARK: - JugglucoNG rendezvous ("jugglucoconnect") client
//
// Signaling only (glucose never passes through it). Requests are HTTP/1.1
// over TLS with a binary body, including on GET, so this speaks raw HTTP on
// an NWConnection. Body = Agent_data (net/ICE/Agent_data.hpp):
//   i32 labelsize, i32 descriptionsize, char side ('0'/'1'),
//   label, NUL, description, NUL, 3 bytes padding (sizeof(Agent_data) == 12)
// Description replies are BackDescription { u32 was; char description[] }.
// /address replies: 4-byte timestamp + NUL-terminated "a=candidate:…".

struct RendezvousClient: Sendable {
    let host: String
    let port: UInt16
    let verifyCertificate: Bool
    let label: String
    let side: Bool
    var requestOverride: (@Sendable (_ host: String, _ method: String, _ path: String, _ body: [UInt8]) async -> Response?)? = nil

    struct Response: Sendable {
        let status: Int
        let body: [UInt8]
    }

    func agentData(_ description: String) -> [UInt8] {
        let labelBytes = Array(label.utf8)
        let descBytes = Array(description.utf8)
        var out: [UInt8] = []
        out.appendLE(Int32(labelBytes.count))
        out.appendLE(Int32(descBytes.count))
        out.append(side ? UInt8(ascii: "1") : UInt8(ascii: "0"))
        out += labelBytes + [0] + descBytes + [0] + [0, 0, 0]
        return out
    }

    func getDescription(timeout: TimeInterval = 10) async -> String? {
        guard let r = await request("GET", "/description", body: agentData(""), timeout: timeout),
              r.status == 200, r.body.count >= 4 + 20 else { return nil }
        return String(decoding: r.body[4...].prefix { $0 != 0 }, as: UTF8.self)
    }

    /// Returns the HTTP status (200 ok, 400 rejected generation, -1 error).
    func putDescription(_ sdp: String, timeout: TimeInterval = 10) async -> Int {
        await request("PUT", "/description", body: agentData(sdp), timeout: timeout)?.status ?? -1
    }

    func putCandidate(_ line: String) async -> Int {
        await request("PUT", "/address", body: agentData(line), timeout: 10)?.status ?? -1
    }

    enum CandidateReply { case candidate(String), empty, error(Int) }

    func getCandidate() async -> CandidateReply {
        guard let r = await request("GET", "/address", body: agentData(""), timeout: 10) else { return .error(-1) }
        guard r.status == 200 else { return .error(r.status) }
        let body = r.body
        if body.count > 4, body.last == 0 {
            let text = String(decoding: body[4..<(body.count - 1)], as: UTF8.self)
            if text.hasPrefix("a=candidate:") || text.hasPrefix("candidate:") { return .candidate(text) }
        }
        return .empty
    }

    func putDone(_ sdp: String) async -> Int {
        await request("PUT", "/done", body: agentData(sdp), timeout: 10)?.status ?? -1
    }

    func putFailure(_ sdp: String) async {
        _ = await request("PUT", "/failure", body: agentData(sdp), timeout: 10)
    }

    /// Long-poll for the peer's ICE generation. Returns the 32-hex token,
    /// `nil` on error, or `.unsupported` on 400.
    enum GenerationReply { case token(String), unsupported, error }

    func watchGeneration(local: String, observedPeer: String?) async -> GenerationReply {
        let payload = observedPeer.map { "\(local):\($0)" } ?? local
        guard let r = await request("PUT", "/generation", body: agentData(payload), timeout: 50) else { return .error }
        if r.status == 400 { return .unsupported }
        guard r.status == 200, r.body.count == 4 + 33, r.body.last == 0 else { return .error }
        let token = String(decoding: r.body[4..<36], as: UTF8.self)
        return token.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) ? .token(token) : .error
    }

    // MARK: HTTP over TLS

    func request(_ method: String, _ path: String, body: [UInt8], timeout: TimeInterval) async -> Response? {
        if let requestOverride { return await requestOverride(host, method, path, body) }
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, host)
        if !verifyCertificate {
            sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, _, complete in complete(true) },
                                                  DispatchQueue.global())
        }
        let params = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return nil }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        let head = "\(method) \(path) HTTP/1.1\r\nHost: \(host)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        let payload = Data(head.utf8) + Data(body)
        let queue = DispatchQueue(label: "com.glucyscope.rendezvous")

        return await withCheckedContinuation { (continuation: CheckedContinuation<Response?, Never>) in
            let state = RequestState(continuation: continuation, connection: connection)
            queue.asyncAfter(deadline: .now() + timeout) { state.finish(nil) }
            connection.stateUpdateHandler = { s in
                switch s {
                case .ready:
                    connection.send(content: payload, completion: .contentProcessed { error in
                        if error != nil { state.finish(nil) } else { state.receive() }
                    })
                case .failed, .cancelled:
                    state.finish(nil)
                case .waiting:
                    state.finish(nil)
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    private final class RequestState: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Response?, Never>?
        private let connection: NWConnection
        private var buffer = Data()

        init(continuation: CheckedContinuation<Response?, Never>, connection: NWConnection) {
            self.continuation = continuation
            self.connection = connection
        }

        func receive() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [self] data, _, complete, error in
                if let data { buffer.append(data) }
                if complete || error != nil {
                    finish(parse())
                } else if let response = parse(requireComplete: true) {
                    finish(response)
                } else {
                    receive()
                }
            }
        }

        /// Parses status + body; with `requireComplete` only when Content-Length is satisfied.
        private func parse(requireComplete: Bool = false) -> Response? {
            let bytes = [UInt8](buffer)
            guard let split = bytes.firstRange(of: [13, 10, 13, 10]) else { return nil }
            let header = String(decoding: bytes[..<split.lowerBound], as: UTF8.self)
            let statusLine = header.split(separator: "\r\n").first ?? ""
            let parts = statusLine.split(separator: " ")
            guard parts.count >= 2, let status = Int(parts[1]) else { return nil }
            let body = Array(bytes[split.upperBound...])
            if requireComplete {
                let lengthLine = header.split(separator: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                guard let lengthLine, let length = Int(lengthLine.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)),
                      body.count >= length else { return nil }
                return Response(status: status, body: Array(body.prefix(length)))
            }
            return Response(status: status, body: body)
        }

        func finish(_ response: Response?) {
            lock.lock()
            let c = continuation
            continuation = nil
            lock.unlock()
            guard let c else { return }
            connection.cancel()
            c.resume(returning: response)
        }
    }
}
