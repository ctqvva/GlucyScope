import Foundation
import Security

// MARK: - Pairings with JugglucoNG phones
//
// Hybrid: GlucyScope creates the pairing (ICE label, password, side 1 =
// receiver/answerer) and advertises it over Bonjour exactly like JugglucoNG's
// "Broadcast on Network" (_jugglucong._tcp, JSON chunked into TXT j0…jN).
// The phone lists it under nearby devices; tapping it imports the same JSON
// a QR scan would and creates a Clone *sender* to this Mac. From then on the
// phone is reached over ICE: LAN signaling when both are home, the rendezvous
// server + STUN/TURN anywhere else.
//
// Local: a phone advertising its Local Clone sender is discovered over
// Bonjour and dialed over TCP (works on the same network only).
//
// The advertised JSON deliberately omits turn/stun/rv/cv/ld: importing those
// keys would overwrite the phone's global Clone network settings.

struct TurnServerConfig: Codable, Hashable, Sendable {
    var host: String
    var port: UInt16 = 3478
    var username: String
    var password: String
}

struct MirrorPairing: Codable, Hashable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable { case hybrid, local }

    var id: UUID
    var kind: Kind
    var name: String
    var label: String
    var password: String
    var createdAt: Date
    var hasSynced: Bool = false
    var enabled: Bool = true

    // Hybrid
    var iceLabel: String = ""
    /// Our ICE side. JugglucoNG's side 0 offers first (the phone sender).
    var side: Bool = true

    // Local
    var hosts: [String] = []
    var port: UInt16 = 8795

    var key: [UInt8]? { password.isEmpty ? nil : MirrorWire.key(fromPassword: password) }

    enum CodingKeys: String, CodingKey {
        case id, kind, name, label, createdAt, hasSynced, enabled, iceLabel, side, hosts, port
    }

    // The password lives in its own 0600 file, not in the pairing list.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        kind = try c.decode(Kind.self, forKey: .kind)
        name = try c.decode(String.self, forKey: .name)
        label = try c.decode(String.self, forKey: .label)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        hasSynced = try c.decodeIfPresent(Bool.self, forKey: .hasSynced) ?? false
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        iceLabel = try c.decodeIfPresent(String.self, forKey: .iceLabel) ?? ""
        side = try c.decodeIfPresent(Bool.self, forKey: .side) ?? true
        hosts = try c.decodeIfPresent([String].self, forKey: .hosts) ?? []
        port = try c.decodeIfPresent(UInt16.self, forKey: .port) ?? 8795
        password = ""
    }

    init(id: UUID = UUID(), kind: Kind, name: String, label: String, password: String, createdAt: Date = Date()) {
        self.id = id
        self.kind = kind
        self.name = name
        self.label = label
        self.password = password
        self.createdAt = createdAt
    }

    /// A fresh Hybrid receiver pairing (JugglucoNG makeICEBackupReceiver).
    static func newHybrid(macName: String) -> MirrorPairing {
        var pairing = MirrorPairing(kind: .hybrid, name: "JugglucoNG phone",
                                    label: asciiLabel("GlucyScope " + macName),
                                    password: randomToken(16))
        pairing.iceLabel = randomToken(32)
        pairing.side = true
        return pairing
    }

    /// The JSON the phone imports: it becomes a sender (nums/scans/stream),
    /// side 0, to our ICE label. Same format as JugglucoNG's mkbackjson.
    var advertisedJSON: String {
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "/", with: "\\/")
        }
        return #"{"ICElabel":"\#(esc(iceLabel))","side":\#(!side),"nums":true,"scans":true,"stream":true,"pass":"\#(esc(password))","label":"\#(esc(label))"} MirrorJuggluco"#
    }

    /// Parses a JugglucoNG mirror JSON (QR / Bonjour TXT payload).
    static func parse(json payload: String, name: String, resolvedHost: String?) -> MirrorPairing? {
        var text = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasSuffix("MirrorJuggluco") { text = String(text.dropLast("MirrorJuggluco".count)).trimmingCharacters(in: .whitespaces) }
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let password = obj["pass"] as? String ?? ""
        let label = obj["label"] as? String ?? ""
        if let ice = obj["ICElabel"] as? String, !ice.isEmpty {
            var pairing = MirrorPairing(kind: .hybrid, name: name, label: label, password: password)
            pairing.iceLabel = ice
            pairing.side = obj["side"] as? Bool ?? false
            return pairing
        }
        var pairing = MirrorPairing(kind: .local, name: name, label: label, password: password)
        var hosts = obj["names"] as? [String] ?? []
        if let resolvedHost, !hosts.contains(resolvedHost) { hosts.insert(resolvedHost, at: 0) }
        pairing.hosts = hosts
        if let port = obj["port"] as? NSNumber { pairing.port = port.uint16Value }
        else if let port = (obj["port"] as? String).flatMap(UInt16.init) { pairing.port = port }
        return pairing
    }

    /// Default rendezvous host: JugglucoNG hostselect(label) = crc32 % list.
    static let defaultRendezvousHosts = ["a.juggluco.nl", "mx.juggluco.nl", "azure.juggluco.nl", "ipv6.juggluco.nl"]

    /// Android's bundled hosts alternate between two independent services.
    /// Use the same hash-selected primary and the next host for failover.
    static func rendezvousHosts(for iceLabel: String, customHost: String) -> [String] {
        if !customHost.isEmpty { return [customHost] }
        let index = rendezvousHostIndex(for: iceLabel)
        return [defaultRendezvousHosts[index], defaultRendezvousHosts[(index + 1) % defaultRendezvousHosts.count]]
    }

    static func defaultRendezvousHost(for iceLabel: String) -> String {
        defaultRendezvousHosts[rendezvousHostIndex(for: iceLabel)]
    }

    private static func rendezvousHostIndex(for iceLabel: String) -> Int {
        let crc = CRC32.checksum(iceLabel.utf8)
        return Int(crc % UInt32(defaultRendezvousHosts.count))
    }

    /// JugglucoNG keeps 16 label *bytes*; stay ASCII so nothing is cut mid-character.
    static func asciiLabel(_ text: String) -> String {
        let ascii = text.unicodeScalars.filter { $0.isASCII && $0.value >= 32 && $0 != "\"" && $0 != "\\" }
        return String(String.UnicodeScalarView(ascii).prefix(16))
    }

    static func randomToken(_ length: Int) -> String {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789")
        var bytes = [UInt8](repeating: 0, count: length)
        _ = SecRandomCopyBytes(kSecRandomDefault, length, &bytes)
        return String(bytes.map { alphabet[Int($0) % alphabet.count] })
    }
}

// MARK: - Global network settings for Hybrid connections

struct HybridNetworkSettings: Codable, Hashable, Sendable {
    var rendezvousHost: String = ""      // empty = JugglucoNG default for the label
    var rendezvousPort: UInt16 = 6789
    var verifyRendezvousCertificate = true
    var useLocalDiscovery = true
    var stunHost = "stun.l.google.com"
    var stunPort: UInt16 = 19302
    var turn: TurnServerConfig?
    var useTurnForStun = false
}

// MARK: - Persistence

enum MirrorPairingStore {
    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("GlucyScope/JugglucoNG", isDirectory: true)
    }

    static func dataDirectory(for pairing: MirrorPairing) -> URL {
        directory.appendingPathComponent("mirror-\(pairing.id.uuidString)", isDirectory: true)
    }

    private static var listURL: URL { directory.appendingPathComponent("pairings.json") }
    private static var settingsURL: URL { directory.appendingPathComponent("network.json") }
    private static func secretURL(_ id: UUID) -> URL { directory.appendingPathComponent("secret-\(id.uuidString)") }

    private static func ensureDirectory() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
    }

    static func load() -> [MirrorPairing] {
        guard let data = try? Data(contentsOf: listURL),
              var list = try? JSONDecoder().decode([MirrorPairing].self, from: data) else { return [] }
        for i in list.indices {
            list[i].password = (try? String(contentsOf: secretURL(list[i].id), encoding: .utf8)) ?? ""
        }
        return list
    }

    static func save(_ pairings: [MirrorPairing]) {
        ensureDirectory()
        if let data = try? JSONEncoder().encode(pairings) { try? data.write(to: listURL, options: .atomic) }
        for p in pairings {
            let url = secretURL(p.id)
            try? Data(p.password.utf8).write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    static func remove(_ pairing: MirrorPairing) {
        try? FileManager.default.removeItem(at: secretURL(pairing.id))
        try? FileManager.default.removeItem(at: dataDirectory(for: pairing))
    }

    static func loadSettings() -> HybridNetworkSettings {
        guard let data = try? Data(contentsOf: settingsURL),
              let s = try? JSONDecoder().decode(HybridNetworkSettings.self, from: data) else { return HybridNetworkSettings() }
        return s
    }

    static func saveSettings(_ settings: HybridNetworkSettings) {
        ensureDirectory()
        if let data = try? JSONEncoder().encode(settings) {
            try? data.write(to: settingsURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: settingsURL.path)
        }
    }
}
