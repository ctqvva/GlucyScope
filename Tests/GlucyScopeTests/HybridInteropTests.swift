import XCTest
@testable import GlucyScope

/// Live interop with JugglucoNG's libjuice + udp_header framing.
/// Build the peer with `Tools/interop/build.sh`, then run with NGPEER=<path>.
/// NGPEER_BIND=127.0.0.1 keeps the run on loopback (avoids per-process
/// network filters such as LuLu holding LAN flows of unsigned test binaries).
final class HybridInteropTests: XCTestCase {
    func testIceAndReliableChannelAgainstJugglucoNGLibjuice() async throws {
        guard let peerPath = ProcessInfo.processInfo.environment["NGPEER"] else {
            throw XCTSkip("Set NGPEER to the ngpeer binary (Tools/interop/build.sh)")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: peerPath)
        let toPeer = Pipe(), fromPeer = Pipe()
        process.standardInput = toPeer
        process.standardOutput = fromPeer
        if let logPath = ProcessInfo.processInfo.environment["NGPEER_STDERR"] {
            FileManager.default.createFile(atPath: logPath, contents: nil)
            process.standardError = FileHandle(forWritingAtPath: logPath)
        }
        try process.run()
        defer { process.terminate() }

        let queue = DispatchQueue(label: "interop.ice")
        if ProcessInfo.processInfo.environment["ICE_DEBUG"] != nil { IceAgent.debug = { print("ICE", $0) } }
        var servers = IceServers(stun: nil, turn: nil)
        servers.loopbackOnly = ProcessInfo.processInfo.environment["NGPEER_BIND"] == "127.0.0.1"
        let agent = IceAgent(queue: queue, servers: servers)
        let lines = PeerLines()
        func send(_ line: String) {
            toPeer.fileHandleForWriting.write(Data((line.replacingOccurrences(of: "\r\n", with: "|").replacingOccurrences(of: "\n", with: "|") + "\n").utf8))
        }
        let connected = expectation(description: "ICE connected")
        var link: IceDataLink?

        queue.sync {
            agent.onCandidate = { send("CAND " + $0) }
            agent.onGatheringDone = { send("RDONE") }
            agent.onStateChange = { state in
                if state == .connected, link == nil {
                    let l = IceDataLink(queue: queue, side: true) { agent.send($0) }
                    agent.onData = { l.handle($0) }
                    link = l
                    connected.fulfill()
                }
            }
        }

        fromPeer.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            for raw in String(decoding: data, as: UTF8.self).split(separator: "\n") {
                let line = String(raw)
                lines.append(line)
                queue.async {
                    if line.hasPrefix("LOCAL ") {
                        // Restore libjuice's CRLF wire format. LF-only test
                        // signaling previously hid a production parser failure.
                        let offer = String(line.dropFirst(6)).replacingOccurrences(of: "|", with: "\r\n")
                        XCTAssertTrue(agent.setRemoteDescription(offer))
                        send("REMOTE " + agent.localDescription())
                        agent.gather()
                    } else if line.hasPrefix("CAND ") {
                        agent.addRemoteCandidate(String(line.dropFirst(5)))
                    } else if line == "DONE" {
                        agent.setRemoteGatheringDone()
                    }
                }
            }
        }

        await fulfillment(of: [connected], timeout: 20)
        let l = try XCTUnwrap(queue.sync { link })
        let started = expectation(description: "START handshake")
        queue.async { l.start { if case .success = $0 { started.fulfill() } } }
        send("RUN")
        await fulfillment(of: [started], timeout: 15)

        let transport = IceMirrorTransport(link: l) {}
        let message = try await transport.read(max: 1024)
        XCTAssertEqual(String(decoding: message, as: UTF8.self), "hello-from-jugglucong")

        try await Task.sleep(nanoseconds: 1_000_000_000)
        let log = lines.all
        XCTAssertTrue(log.contains("START_ACKED"), "peer saw our START echo: \(log)")
        XCTAssertTrue(log.contains("GOT_ASK 0"), "peer received our ASK for transaction 0")
        XCTAssertTrue(log.contains("SENT"), "peer received our DATA acknowledgement")
        send("QUIT")
        queue.sync { agent.close() }
    }
}

final class PeerLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ l: String) { lock.lock(); lines.append(l); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
}
