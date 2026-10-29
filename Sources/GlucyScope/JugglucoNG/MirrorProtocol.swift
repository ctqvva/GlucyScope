import Foundation
import Security

// MARK: - Juggluco / JugglucoNG mirror wire protocol
//
// The mirror replicates the sender's data files (sensors.dat, per-sensor
// polls.dat / rawpolls.dat / info.dat, calibration profiles, …) into the
// receiver with open/write/close/"file once" commands. Structures are the
// sender's native little-endian C layouts (Common/src/main/cpp/net/comtypes.hpp).
// Every command is padded to a 4-byte boundary inside a frame.

enum MirrorCommand: UInt16 {
    case open = 1            // sopen
    case makeLength = 2      // smklen
    case write = 3           // swrite
    case close = 4           // sclose
    case backup = 5          // sbackup
    case backupStop = 7      // sbackupstop
    case render = 8          // srender
    case newNums = 9         // snewnums (unused by receivers)
    case nums = 10           // snums
    case numLastPos = 11     // snumnr
    case ack = 12            // sack
    case numInit = 13        // snuminit
    case askLastNum = 14     // sasklastnum
    case askFile = 15        // saskfile
    case upToDate = 16       // suptodate
    case fileOnce = 17       // sfileonce
    case wakeupStream = 18   // swakeupstream
    case glucose = 19        // sglucose
    case resetDevices = 20   // sresetdevices
    case startSendCalibrate = 21 // sStartSendCalibrate
    case blueWatch = 22      // sBlueWatch
}

enum MirrorWire {
    /// Raw (unencrypted) answer to an in-frame `sack`.
    static let ackResult: UInt32 = 917_521

    /// Sender magic: 10 fixed bytes + 4 random bytes (last byte non-zero,
    /// zero means "new connection, reset what you know about me").
    static let sendMagicPrefix: [UInt8] = [218, 173, 190, 237, 222, 237, 190, 239, 209, 239]
    static let sendMagicLength = 14
    /// Receiver magic: the dialer compares all but the last 4 bytes; a zero
    /// final byte asks the sender to forget its progress and resend everything.
    static let receiveMagic: [UInt8] = [UInt8(ascii: "g"), 249, 45, UInt8(ascii: "B"), UInt8(ascii: "4"), 128, 40, 222, 186, 129, 63, 0, 0, 0, 1]

    static let labelLength = 16
    static let nonceHalfLength = 8
    static let tagLength = 16
    static let maximumFrame = 256 * 1024 * 1024

    // sfileonce `dowith` flags (net/backup.hpp)
    static let streamUpdateBit: UInt16 = 1 << 15
    static let historyUpdateBits: UInt16 = 1 << 14
    static let calibratedUpdateBits: UInt16 = 3 << 14
    static let sensorIndexMask: UInt16 = 0x3FFF

    /// The JugglucoNG pairing password is stored XOR'd with this table and the
    /// result is the 16-byte ASCON key (Backup::setpass in datbackup.hpp).
    static let passwordRemix: [UInt8] = [
        0x19, 0xED, 0xA0, 0x4A, 0x94, 0x9D, 0x0C, 0xD7,
        0x82, 0x4A, 0x74, 0xA9, 0x0E, 0x71, 0x84, 0x8B,
    ]

    static func key(fromPassword password: String) -> [UInt8] {
        let bytes = Array(password.utf8.prefix(16))
        guard !bytes.isEmpty else { return [UInt8](repeating: 0, count: 16) }
        var key = passwordRemix
        for (i, b) in bytes.enumerated() { key[i] = b ^ passwordRemix[i] }
        return key
    }

    static func paddedLabel(_ label: String) -> [UInt8] {
        var bytes = Array(label.utf8.prefix(labelLength))
        bytes += [UInt8](repeating: 0, count: labelLength - bytes.count)
        return bytes
    }

    static func makeSendMagic(newConnection: Bool) -> [UInt8] {
        var magic = sendMagicPrefix
        var random = [UInt8](repeating: 0, count: 4)
        repeat {
            _ = SecRandomCopyBytes(kSecRandomDefault, 4, &random)
        } while random[3] == 0
        if newConnection { random[3] = 0 }
        magic += random
        return magic
    }

    static func randomBytes(_ count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return bytes
    }

    @inline(__always) static func align4(_ n: Int) -> Int { (n + 3) & ~3 }
}

// MARK: - Little-endian byte access

extension Array where Element == UInt8 {
    @inline(__always) func u16(_ at: Int) -> UInt16 {
        UInt16(self[at]) | UInt16(self[at + 1]) << 8
    }

    @inline(__always) func i16(_ at: Int) -> Int16 { Int16(bitPattern: u16(at)) }

    @inline(__always) func u32(_ at: Int) -> UInt32 {
        UInt32(self[at]) | UInt32(self[at + 1]) << 8 | UInt32(self[at + 2]) << 16 | UInt32(self[at + 3]) << 24
    }

    @inline(__always) func i32(_ at: Int) -> Int32 { Int32(bitPattern: u32(at)) }

    @inline(__always) func u64(_ at: Int) -> UInt64 {
        UInt64(u32(at)) | UInt64(u32(at + 4)) << 32
    }

    @inline(__always) func f32(_ at: Int) -> Float { Float(bitPattern: u32(at)) }

    @inline(__always) func f64(_ at: Int) -> Double { Double(bitPattern: u64(at)) }

    /// NUL-terminated string starting at `at`, limited to `maxLength` bytes.
    func cString(_ at: Int, maxLength: Int) -> String {
        let end = Swift.min(count, at + maxLength)
        var stop = at
        while stop < end && self[stop] != 0 { stop += 1 }
        return String(decoding: self[at..<stop], as: UTF8.self)
    }

    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
