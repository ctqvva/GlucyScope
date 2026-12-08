import Foundation
import Network
import OSLog

// MARK: - Connection status shared by Hybrid and Local connections

enum MirrorLinkStatus: Equatable, Sendable {
    case idle
    case waitingForPhone          // offer not seen yet (phone offline / not paired yet)
    case negotiating(viaLAN: Bool)
    case connected(route: String) // "LAN", "direct", "relay", "TCP"
    case failed(String)

    var summary: String {
        switch self {
        case .idle: return "Off"
        case .waitingForPhone: return "Waiting for phone"
        case .negotiating(let lan): return lan ? "Connecting (LAN)" : "Connecting (internet)"
        case .connected(let route): return "Connected · \(route)"
        case .failed(let why): return "Retrying · \(why)"
        }
    }

    var isConnected: Bool { if case .connected = self { return true }; return false }
}

protocol MirrorConnection: AnyObject, Sendable {
    func start()
    func stop()
}

// MARK: - Hybrid (ICE) connection — side 1 of a JugglucoNG Hybrid Clone

/// One receiver's first-sync state outlives any individual ICE generation.
actor HybridMirrorSessions {
    private var hasSynced: Bool

    init(hasSynced: Bool) { self.hasSynced = hasSynced }

    func run(transport: MirrorTransport, label: String, key: [UInt8], store: MirrorFileStore,
             events: @escaping @Sendable (MirrorEvent) async -> Void) async throws {
        try Task.checkCancellation()
        let config = MirrorSessionConfig(label: label, key: key, role: .acceptor, requestFullResend: !hasSynced)
        let session = MirrorSession(transport: transport, config: config, store: store) { event in
            // The nonce exchange does not verify the key or finish the first
            // transfer. Android sends suptodate after its update pass.
            if case .upToDate = event { await self.markSynced() }
            await events(event)
        }
        try await session.run()
    }

    private func markSynced() { hasSynced = true }
}

final class HybridMirrorConnection: MirrorConnection, @unchecked Sendable {
    private let pairing: MirrorPairing
    private let settings: HybridNetworkSettings
    private let store: MirrorFileStore
    private let queue: DispatchQueue
    private let sessions: HybridMirrorSessions
    private let rendezvousRequest: (@Sendable (String, String, String, [UInt8]) async -> RendezvousClient.Response?)?
    private let fallbackDelay: Duration
    private let negotiationTimeout: DispatchTimeInterval
    private let iceServersOverride: IceServers?
    private let log = Logger(subsystem: "com.glucyscope.app", category: "hybrid")
    private let statusHandler: @Sendable (MirrorLinkStatus) -> Void
    private let eventHandler: @Sendable (MirrorEvent) async -> Void

    private var generation: Generation?
    private var generationCounter = 0
    private var running = false
    private var retryDelay: TimeInterval = 1

    private final class Generation {
        let number: Int
        let token: String
        let agent: IceAgent
        var local: LocalIceSignal?
        let primaryRendezvous: RendezvousClient
        // Every operation after accepting a WAN offer must stay on the
        // service that owns that offer, not just the hash-selected primary.
        var activeRendezvous: RendezvousClient?
        var remoteSet = false
        var remoteWasLocal = false
        var cancelled = false
        var rendezvousCancelled = false
        var gatheringDone = false
        var startDone = false
        var doneSent = false
        var link: IceDataLink?
        var session: Task<Void, Never>?
        var tasks: [Task<Void, Never>] = []

        init(number: Int, token: String, agent: IceAgent, rendezvous: RendezvousClient) {
            self.number = number
            self.token = token
            self.agent = agent
            self.primaryRendezvous = rendezvous
        }
    }

    init(pairing: MirrorPairing, settings: HybridNetworkSettings, store: MirrorFileStore,
         status: @escaping @Sendable (MirrorLinkStatus) -> Void,
         events: @escaping @Sendable (MirrorEvent) async -> Void,
         rendezvousRequest: (@Sendable (String, String, String, [UInt8]) async -> RendezvousClient.Response?)? = nil,
         fallbackDelay: Duration = .seconds(2),
         negotiationTimeout: DispatchTimeInterval = .seconds(90), iceServersOverride: IceServers? = nil) {
        self.pairing = pairing
        self.settings = settings
        self.store = store
        self.sessions = HybridMirrorSessions(hasSynced: pairing.hasSynced)
        self.rendezvousRequest = rendezvousRequest
        self.fallbackDelay = fallbackDelay
        self.negotiationTimeout = negotiationTimeout
        self.iceServersOverride = iceServersOverride
        self.queue = DispatchQueue(label: "com.glucyscope.hybrid.\(pairing.id.uuidString.prefix(8))")
        self.statusHandler = status
        self.eventHandler = events
    }

    func start() {
        queue.async { [self] in
            guard !running else { return }
            running = true
            newGeneration()
        }
    }

    func stop() {
        queue.async { [self] in
            running = false
            if let g = generation { log.info("Hybrid generation \(g.number) stopped locally") }
            teardown(notifyPeer: true)
            statusHandler(.idle)
        }
    }

    /// Network path changed: renegotiate unless the current path is LAN-healthy.
    func networkChanged() {
        queue.async { [self] in
            guard running else { return }
            if let g = generation {
                if g.link != nil, g.agent.state == .connected, g.remoteWasLocal { return }
                log.info("Hybrid generation \(g.number) restarting after a local network path change")
            }
            retryDelay = 1
            newGeneration()
        }
    }

    // MARK: Generation lifecycle (ICEConnect::newConnection / initAgent)

    private func newGeneration() {
        teardown(notifyPeer: false)
        guard running, let key = pairing.key else {
            if pairing.key == nil { statusHandler(.failed("pairing has no password")) }
            return
        }
        generationCounter += 1
        let number = generationCounter
        let hosts = MirrorPairing.rendezvousHosts(for: pairing.iceLabel, customHost: settings.rendezvousHost)
        let endpoints = hosts.map { host in
            RendezvousClient(host: host, port: settings.rendezvousPort,
                             verifyCertificate: settings.rendezvousHost.isEmpty || settings.verifyRendezvousCertificate,
                             label: pairing.iceLabel, side: pairing.side, requestOverride: rendezvousRequest)
        }
        let rendezvous = endpoints[0]
        var servers = IceServers()
        if settings.useTurnForStun, let turn = settings.turn { servers.stun = (turn.host, turn.port) }
        else if !settings.stunHost.isEmpty { servers.stun = (settings.stunHost, settings.stunPort) }
        servers.turn = settings.turn
        let agent = IceAgent(queue: queue, servers: iceServersOverride ?? servers)
        let token = MirrorWire.randomBytes(16).map { String(format: "%02x", $0) }.joined()
        let g = Generation(number: number, token: token, agent: agent, rendezvous: rendezvous)
        generation = g
        statusHandler(.waitingForPhone)
        log.info("Hybrid generation \(number) rendezvous \(rendezvous.host, privacy: .public)")

        agent.onStateChange = { [weak self, weak g] state in
            guard let self, let g, self.generation === g else { return }
            switch state {
            case .connected: self.iceConnected(g)
            case .failed: self.restart(g, reason: "ICE failed", reportFailure: true)
            default: break
            }
        }
        agent.onCandidate = { [weak self, weak g] line in
            guard let self, let g, self.generation === g else { return }
            if g.remoteWasLocal { g.local?.publishCandidate(line) } else { self.putCandidate(g, line) }
        }
        agent.onGatheringDone = { [weak self, weak g] in
            guard let self, let g, self.generation === g else { return }
            g.gatheringDone = true
            if g.remoteWasLocal { g.local?.publishGatheringDone() } else { self.maybePutDone(g) }
        }

        if settings.useLocalDiscovery {
            let local = LocalIceSignal(label: pairing.iceLabel, side: pairing.side, key: key, generation: token, queue: queue)
            local.onDescription = { [weak self, weak g] sdp in
                guard let self, let g else { return false }
                return self.applyRemote(g, sdp, via: nil)
            }
            local.onCandidate = { [weak g] line in
                guard let g, g.remoteWasLocal else { return }
                g.agent.addRemoteCandidate(line)
            }
            local.onGatheringDone = { [weak g] in
                guard let g, g.remoteWasLocal else { return }
                g.agent.setRemoteGatheringDone()
            }
            local.onPeerGenerationChanged = { [weak self, weak g] in
                guard let self, let g else { return }
                self.restart(g, reason: "phone renegotiated via LAN", reportFailure: false, immediate: true)
            }
            if local.start() { g.local = local }
        }

        // Try the same two public services as Android. Give the primary a
        // head start, but don't wait indefinitely when the phone used its
        // alternate. The serial queue claims at most one offer per generation.
        for (index, endpoint) in endpoints.enumerated() {
            let delay = fallbackDelay
            g.tasks.append(Task { [weak self, weak g] in
                if index > 0 { try? await Task.sleep(for: delay) }
                while !Task.isCancelled, let self, let g {
                    let awaiting = await self.onQueue {
                        self.generation === g && self.isActive(g) && !g.remoteSet
                    }
                    guard awaiting, !Task.isCancelled else { return }
                    if let sdp = await endpoint.getDescription() {
                        let claimed = await self.onQueue { self.applyRemote(g, sdp, via: endpoint) }
                        if claimed { return }
                    }
                    try? await Task.sleep(for: .seconds(5))
                }
            })
        }

        // Peer generation watch (side 1: watchPeerGeneration).
        g.tasks.append(Task { [weak self, weak g] in
            var observed: String?
            var delay: UInt64 = 2
            while let self, let g, self.isActive(g) {
                switch await g.primaryRendezvous.watchGeneration(local: g.token, observedPeer: observed) {
                case .unsupported:
                    return
                case .error:
                    try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                    delay = min(delay * 2, 30)
                case .token(let peer):
                    delay = 2
                    let lanPeer = await self.onQueue { g.local?.peerGeneration ?? "" }
                    if observed == nil || peer == lanPeer {
                        observed = peer
                    } else if peer != observed {
                        await self.onQueue { self.restart(g, reason: "rendezvous reported a peer generation change", reportFailure: false, immediate: true) }
                        return
                    }
                }
            }
        })
    }

    /// applyRemoteDescription + putDescription + candidate reader + gathering.
    private func applyRemote(_ g: Generation, _ sdp: String, via rendezvous: RendezvousClient?) -> Bool {
        guard generation === g, isActive(g), !g.remoteSet, g.agent.setRemoteDescription(sdp) else { return false }
        let fromLAN = rendezvous == nil
        g.remoteSet = true
        g.remoteWasLocal = fromLAN
        g.activeRendezvous = rendezvous
        if let rendezvous {
            log.info("Hybrid generation \(g.number) accepted offer via \(rendezvous.host, privacy: .public)")
        }
        g.local?.setAcceptedRemoteDescription(sdp)
        if fromLAN { g.rendezvousCancelled = true }
        statusHandler(.negotiating(viaLAN: fromLAN))

        let answer = g.agent.localDescription()
        if fromLAN {
            g.local?.publishDescription(answer)
        } else if let rendezvous {
            g.tasks.append(Task { [weak self, weak g] in
                while let self, let g, self.isActive(g), !g.remoteWasLocal {
                    let status = await rendezvous.putDescription(answer)
                    if status == 200 { break }
                    if status == 400 {
                        await self.onQueue { self.restart(g, reason: "rendezvous rejected answer", reportFailure: false) }
                        return
                    }
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                }
            })
            g.tasks.append(Task { [weak self, weak g] in
                var errors = 0
                while let self, let g, self.isActive(g), !g.rendezvousCancelled {
                    switch await rendezvous.getCandidate() {
                    case .candidate(let line):
                        errors = 0
                        await self.onQueue { if self.isActive(g) { g.agent.addRemoteCandidate(line) } }
                    case .empty:
                        if await self.onQueue({ g.link != nil }) {
                            await self.onQueue { g.agent.setRemoteGatheringDone() }
                            return
                        }
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                    case .error(let code):
                        errors += 1
                        if errors >= 5 {
                            let connected = await self.onQueue { g.link != nil }
                            if !connected { await self.onQueue { self.restart(g, reason: "rendezvous unavailable", reportFailure: false) } }
                            return
                        }
                        try? await Task.sleep(nanoseconds: (code == 400 ? 2 : 10) * 1_000_000_000)
                    }
                }
            })
        }
        g.agent.gather()
        // ICE nomination creates a link but isn't enough: both directions of
        // START must complete before this generation can carry mirror data.
        queue.asyncAfter(deadline: .now() + negotiationTimeout) { [weak self, weak g] in
            guard let self, let g, self.generation === g, !g.startDone else { return }
            let reason = g.link == nil ? "connection timed out" : "mirror START timed out"
            self.restart(g, reason: reason, reportFailure: true)
        }
        return true
    }

    private func putCandidate(_ g: Generation, _ line: String) {
        guard let rendezvous = g.activeRendezvous else { return }
        g.tasks.append(Task { [weak self, weak g] in
            for _ in 0..<20 {
                guard let self, let g, self.isActive(g), !g.remoteWasLocal else { return }
                let status = await rendezvous.putCandidate(line)
                if status == 200 { return }
                if status == 400 {
                    await self.onQueue { self.restart(g, reason: "candidate rejected", reportFailure: false) }
                    return
                }
                try? await Task.sleep(nanoseconds: 20_000_000_000)
            }
        })
    }

    /// on_gathering_done1: /done is published once START completed.
    private func maybePutDone(_ g: Generation) {
        guard g.gatheringDone, g.startDone, !g.doneSent,
              let rendezvous = g.activeRendezvous else { return }
        g.doneSent = true
        let sdp = g.agent.localDescription()
        g.tasks.append(Task { [weak self, weak g] in
            while let self, let g, self.isActive(g) {
                let status = await rendezvous.putDone(sdp)
                if status == 200 || status == 400 { return }
                try? await Task.sleep(nanoseconds: 10_000_000_000)
            }
        })
    }

    // MARK: Connected (on_state_changed1 CONNECTED → START → receiver)

    private func iceConnected(_ g: Generation) {
        guard g.link == nil else { return }
        g.local?.markConnected()
        let agent = g.agent
        let link = IceDataLink(queue: queue, side: pairing.side) { [weak agent] bytes in agent?.send(bytes) ?? false }
        agent.onData = { [weak link] data in link?.handle(data) }
        link.onPeerEnded = { [weak self, weak g] in
            guard let self, let g else { return }
            self.restart(g, reason: "phone closed the connection", reportFailure: false)
        }
        g.link = link
        let route = g.remoteWasLocal ? "LAN" : (agent.route == .relay ? "relay" : "direct")
        link.start { [weak self, weak g] result in
            guard let self, let g, self.isActive(g) else { return }
            guard case .success = result else { return }
            g.startDone = true
            self.maybePutDone(g)
            self.retryDelay = 1
            self.statusHandler(.connected(route: route))
            self.runSession(g, link)
        }
    }

    private func runSession(_ g: Generation, _ link: IceDataLink) {
        guard let key = pairing.key else { return }
        let transport = IceMirrorTransport(link: link) {}
        let sessions = self.sessions, label = pairing.label, store = self.store, events = eventHandler
        g.session = Task { [weak self, weak g] in
            do {
                try await sessions.run(transport: transport, label: label, key: key, store: store, events: events)
            } catch {
                guard let self, let g else { return }
                await self.onQueue {
                    if case MirrorError.stoppedBySender = error {
                        self.restart(g, reason: "phone stopped mirroring", reportFailure: false)
                    } else {
                        self.restart(g, reason: error.localizedDescription, reportFailure: false)
                    }
                }
            }
        }
    }

    // MARK: Teardown / restart

    private func restart(_ g: Generation, reason: String, reportFailure: Bool, immediate: Bool = false) {
        guard generation === g, running else { return }
        let signaling = g.remoteSet ? (g.remoteWasLocal ? "LAN" : "rendezvous") : "pending"
        log.info("Hybrid generation \(g.number) restart (\(signaling, privacy: .public) signaling): \(reason, privacy: .public)")
        if reportFailure, let rendezvous = g.activeRendezvous {
            let sdp = g.agent.localDescription()
            Task { await rendezvous.putFailure(sdp) }
        }
        teardown(notifyPeer: true)
        statusHandler(.failed(reason))
        let delay = immediate ? 0.2 : retryDelay
        retryDelay = min(retryDelay * 2, 30)
        let expected = generationCounter
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.running, self.generationCounter == expected, self.generation == nil else { return }
            self.newGeneration()
        }
    }

    private func teardown(notifyPeer: Bool) {
        guard let g = generation else { return }
        generation = nil
        g.cancelled = true
        g.rendezvousCancelled = true
        g.tasks.forEach { $0.cancel() }
        g.session?.cancel()
        g.link?.shutdown(notifyPeer: notifyPeer)
        g.local?.stop()
        g.agent.close()
    }

    private func isActive(_ g: Generation) -> Bool { !g.cancelled && running }

    private func onQueue<T>(_ body: @escaping () -> T) async -> T {
        await withCheckedContinuation { c in queue.async { c.resume(returning: body()) } }
    }
}

// MARK: - Local (TCP) connection — active receiver of a passive Local Clone sender

final class LocalMirrorConnection: MirrorConnection, @unchecked Sendable {
    private let pairing: MirrorPairing
    private let store: MirrorFileStore
    private let statusHandler: @Sendable (MirrorLinkStatus) -> Void
    private let eventHandler: @Sendable (MirrorEvent) async -> Void
    private var task: Task<Void, Never>?
    private let connect: @Sendable (String, UInt16) async -> MirrorTransport?

    init(pairing: MirrorPairing, store: MirrorFileStore,
         status: @escaping @Sendable (MirrorLinkStatus) -> Void,
         events: @escaping @Sendable (MirrorEvent) async -> Void,
         connect: @escaping @Sendable (String, UInt16) async -> MirrorTransport? = {
             await TCPMirrorTransport.connect(host: $0, port: $1)
         }) {
        self.pairing = pairing
        self.store = store
        self.statusHandler = status
        self.eventHandler = events
        self.connect = connect
    }

    func start() {
        guard task == nil else { return }
        let pairing = self.pairing, store = self.store, status = statusHandler, events = eventHandler, connect = self.connect
        task = Task.detached {
            var delay: UInt64 = 2
            var synced = pairing.hasSynced
            while !Task.isCancelled {
                var failure = "phone not reachable"
                for host in pairing.hosts {
                    guard !Task.isCancelled else { break }
                    status(.negotiating(viaLAN: true))
                    guard let transport = await connect(host, pairing.port) else { continue }
                    guard !Task.isCancelled else { await transport.close(); break }
                    let session = MirrorSession(
                        transport: transport,
                        config: MirrorSessionConfig(label: pairing.label, key: pairing.key, role: .dialer, requestFullResend: !synced),
                        store: store, emit: { event in
                            guard !Task.isCancelled else { return }
                            if case .handshakeCompleted = event { status(.connected(route: "TCP")) }
                            await events(event)
                        })
                    do {
                        try await withTaskCancellationHandler {
                            try await session.run()
                        } onCancel: {
                            Task { await transport.close() }
                        }
                    } catch {
                        failure = error.localizedDescription
                    }
                    // A TCP connect alone does not prove the mirror handshake
                    // succeeded. Failed attempts keep the first-sync reset
                    // request on the next connection.
                    let completed = await session.completedHandshake
                    synced = synced || completed
                    if completed { delay = 2 }
                    await transport.close()
                    break
                }
                if Task.isCancelled { break }
                status(.failed(failure))
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                delay = min(delay * 2, 60)
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        statusHandler(.idle)
    }
}

// MARK: - TCP transport (NWConnection)

final class TCPMirrorTransport: MirrorTransport, @unchecked Sendable {
    private let connection: NWConnection

    private init(connection: NWConnection) { self.connection = connection }

    static func connect(host: String, port: UInt16, timeout: TimeInterval = 8) async -> TCPMirrorTransport? {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return nil }
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 50
        tcp.keepaliveInterval = 45
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: NWParameters(tls: nil, tcp: tcp))
        let queue = DispatchQueue(label: "com.glucyscope.tcpmirror")
        let ready: Bool = await withCheckedContinuation { c in
            let once = OnceFlag()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: if once.take() { c.resume(returning: true) }
                case .failed, .cancelled, .waiting: if once.take() { c.resume(returning: false) }
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { if once.take() { c.resume(returning: false) } }
        }
        guard ready else { connection.cancel(); return nil }
        return TCPMirrorTransport(connection: connection)
    }

    func read(max: Int) async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { c in
            connection.receive(minimumIncompleteLength: 1, maximumLength: max) { data, _, complete, error in
                if let data, !data.isEmpty { c.resume(returning: [UInt8](data)) }
                else if error != nil || complete { c.resume(throwing: MirrorError.closed) }
                else { c.resume(throwing: MirrorError.closed) }
            }
        }
    }

    func write(_ bytes: [UInt8]) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            connection.send(content: Data(bytes), completion: .contentProcessed { error in
                if error != nil { c.resume(throwing: MirrorError.closed) } else { c.resume() }
            })
        }
    }

    func close() async { connection.cancel() }
}

final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false
    func take() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if taken { return false }
        taken = true
        return true
    }
}
