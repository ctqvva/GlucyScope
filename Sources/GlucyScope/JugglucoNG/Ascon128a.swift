import Foundation

// MARK: - ASCON-128a AEAD (bit-compatible with Juggluco's patched LibAscon)
//
// Juggluco's mirror protocol keeps ONE context per connection and never
// re-initialises it: LibAscon's `*_final()` was patched to skip the context
// cleanup, so the sponge state chains from message to message, and switching
// between encrypting and decrypting re-runs the associated-data finalisation
// (the `x4 ^= 1` domain separator). Both peers perform the same sequence of
// operations, so the states stay in lock-step. This type reproduces that
// state machine exactly; `seal`/`open` are the standard one-shot forms used by
// the LAN ICE signal.

struct Ascon128a {
    static let keyLength = 16
    static let nonceLength = 16
    static let tagLength = 16

    private enum Flow {
        case initialised
        case assocUpdated
        case encryptUpdated
        case decryptUpdated
    }

    private static let rate = 8
    private static let doubleRate = 16
    private static let iv: UInt64 = 0x8080_0C08_0000_0000
    private static let roundConstants: [UInt64] = [
        0xF0, 0xE1, 0xD2, 0xC3, 0xB4, 0xA5, 0x96, 0x87, 0x78, 0x69, 0x5A, 0x4B,
    ]

    private var x0: UInt64 = 0, x1: UInt64 = 0, x2: UInt64 = 0, x3: UInt64 = 0, x4: UInt64 = 0
    private var k0: UInt64 = 0, k1: UInt64 = 0
    private var buffer = [UInt8](repeating: 0, count: 16)
    private var bufferLength = 0
    private var flow: Flow = .initialised

    init(key: [UInt8], nonce: [UInt8]) {
        precondition(key.count == Self.keyLength && nonce.count == Self.nonceLength)
        k0 = Self.load(key, 0)
        k1 = Self.load(key, 8)
        x0 = Self.iv
        x1 = k0
        x2 = k1
        x3 = Self.load(nonce, 0)
        x4 = Self.load(nonce, 8)
        permute(rounds: 12)
        x3 ^= k0
        x4 ^= k1
        bufferLength = 0
        flow = .initialised
    }

    // MARK: Streaming API (LibAscon semantics)

    mutating func associatedDataUpdate(_ data: [UInt8]) {
        guard !data.isEmpty else { return }
        flow = .assocUpdated
        _ = accumulate(data) { state, block, _ in
            state.x0 ^= Self.load(block, 0)
            state.x1 ^= Self.load(block, 8)
            state.permute(rounds: 8)
            return []
        }
    }

    mutating func encryptUpdate(_ plaintext: [UInt8]) -> [UInt8] {
        if flow != .encryptUpdated { finaliseAssociatedData() }
        flow = .encryptUpdated
        return accumulate(plaintext) { state, block, _ in
            state.x0 ^= Self.load(block, 0)
            state.x1 ^= Self.load(block, 8)
            var out = [UInt8](repeating: 0, count: 16)
            Self.store(state.x0, into: &out, at: 0)
            Self.store(state.x1, into: &out, at: 8)
            state.permute(rounds: 8)
            return out
        }
    }

    /// Returns the remaining ciphertext bytes and the tag.
    mutating func encryptFinal(tagLength: Int = Ascon128a.tagLength) -> (ciphertext: [UInt8], tag: [UInt8]) {
        if flow != .encryptUpdated { finaliseAssociatedData() }
        var out = [UInt8](repeating: 0, count: bufferLength)
        if bufferLength >= Self.rate {
            x0 ^= Self.load(buffer, 0)
            let secondHalf = bufferLength - Self.rate
            x1 ^= Self.loadVar(buffer, Self.rate, secondHalf)
            x1 ^= Self.padding(secondHalf)
            Self.store(x0, into: &out, at: 0)
            Self.storeVar(x1, into: &out, at: Self.rate, count: secondHalf)
        } else {
            x0 ^= Self.loadVar(buffer, 0, bufferLength)
            x0 ^= Self.padding(bufferLength)
            Self.storeVar(x0, into: &out, at: 0, count: bufferLength)
        }
        x2 ^= k0
        x3 ^= k1
        permute(rounds: 12)
        x3 ^= k0
        x4 ^= k1
        let tag = generateTag(length: tagLength)
        bufferLength = 0
        return (out, tag)
    }

    mutating func decryptUpdate(_ ciphertext: [UInt8]) -> [UInt8] {
        if flow != .decryptUpdated { finaliseAssociatedData() }
        flow = .decryptUpdated
        return accumulate(ciphertext) { state, block, _ in
            let c0 = Self.load(block, 0)
            let c1 = Self.load(block, 8)
            var out = [UInt8](repeating: 0, count: 16)
            Self.store(state.x0 ^ c0, into: &out, at: 0)
            Self.store(state.x1 ^ c1, into: &out, at: 8)
            state.x0 = c0
            state.x1 = c1
            state.permute(rounds: 8)
            return out
        }
    }

    /// Returns the remaining plaintext bytes and whether the tag verified.
    mutating func decryptFinal(expectedTag: [UInt8]) -> (plaintext: [UInt8], valid: Bool) {
        if flow != .decryptUpdated { finaliseAssociatedData() }
        var out = [UInt8](repeating: 0, count: bufferLength)
        if bufferLength >= Self.rate {
            let c0 = Self.load(buffer, 0)
            let secondHalf = bufferLength - Self.rate
            let c1 = Self.loadVar(buffer, Self.rate, secondHalf)
            Self.store(x0 ^ c0, into: &out, at: 0)
            Self.storeVar(x1 ^ c1, into: &out, at: Self.rate, count: secondHalf)
            x0 = c0
            x1 &= ~Self.byteMask(secondHalf)
            x1 |= c1
            x1 ^= Self.padding(secondHalf)
        } else {
            let c0 = Self.loadVar(buffer, 0, bufferLength)
            Self.storeVar(x0 ^ c0, into: &out, at: 0, count: bufferLength)
            x0 &= ~Self.byteMask(bufferLength)
            x0 |= c0
            x0 ^= Self.padding(bufferLength)
        }
        x2 ^= k0
        x3 ^= k1
        permute(rounds: 12)
        x3 ^= k0
        x4 ^= k1
        let computed = generateTag(length: expectedTag.count)
        var diff: UInt8 = 0
        for i in 0..<expectedTag.count { diff |= computed[i] ^ expectedTag[i] }
        bufferLength = 0
        return (out, diff == 0)
    }

    // MARK: One-shot (standard ASCON-128a)

    static func seal(key: [UInt8], nonce: [UInt8], associatedData: [UInt8], plaintext: [UInt8]) -> (ciphertext: [UInt8], tag: [UInt8]) {
        var ctx = Ascon128a(key: key, nonce: nonce)
        ctx.associatedDataUpdate(associatedData)
        var ct = ctx.encryptUpdate(plaintext)
        let (tail, tag) = ctx.encryptFinal()
        ct += tail
        return (ct, tag)
    }

    static func open(key: [UInt8], nonce: [UInt8], associatedData: [UInt8], ciphertext: [UInt8], tag: [UInt8]) -> [UInt8]? {
        var ctx = Ascon128a(key: key, nonce: nonce)
        ctx.associatedDataUpdate(associatedData)
        var pt = ctx.decryptUpdate(ciphertext)
        let (tail, valid) = ctx.decryptFinal(expectedTag: tag)
        guard valid else { return nil }
        pt += tail
        return pt
    }

    // MARK: Internals

    private mutating func finaliseAssociatedData() {
        if flow == .assocUpdated {
            if bufferLength >= Self.rate {
                x0 ^= Self.load(buffer, 0)
                let secondHalf = bufferLength - Self.rate
                x1 ^= Self.loadVar(buffer, Self.rate, secondHalf)
                x1 ^= Self.padding(secondHalf)
            } else {
                x0 ^= Self.loadVar(buffer, 0, bufferLength)
                x0 ^= Self.padding(bufferLength)
            }
            permute(rounds: 8)
        }
        x4 ^= 1
        bufferLength = 0
    }

    /// LibAscon `buffered_accumulation` with a 16-byte block.
    private mutating func accumulate(_ input: [UInt8], absorb: (inout Ascon128a, [UInt8], Int) -> [UInt8]) -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(input.count + 16)
        var index = 0
        var remaining = input.count
        if bufferLength > 0 {
            let take = min(Self.doubleRate - bufferLength, remaining)
            for i in 0..<take { buffer[bufferLength + i] = input[i] }
            bufferLength += take
            index += take
            remaining -= take
            if bufferLength == Self.doubleRate {
                output += absorb(&self, buffer, 0)
                bufferLength = 0
            }
        }
        while remaining >= Self.doubleRate {
            output += absorb(&self, Array(input[index..<(index + Self.doubleRate)]), 0)
            index += Self.doubleRate
            remaining -= Self.doubleRate
        }
        if remaining > 0 {
            for i in 0..<remaining { buffer[i] = input[index + i] }
            bufferLength = remaining
        }
        return output
    }

    private mutating func generateTag(length: Int) -> [UInt8] {
        var tag = [UInt8](repeating: 0, count: length)
        var offset = 0
        var left = length
        while left > 16 {
            Self.store(x3, into: &tag, at: offset)
            Self.store(x4, into: &tag, at: offset + 8)
            permute(rounds: 12)
            offset += 16
            left -= 16
        }
        let first = min(8, left)
        Self.storeVar(x3, into: &tag, at: offset, count: first)
        Self.storeVar(x4, into: &tag, at: offset + first, count: min(8, left - first))
        return tag
    }

    private mutating func permute(rounds: Int) {
        for constant in Self.roundConstants.suffix(rounds) {
            x2 ^= constant
            x0 ^= x4; x4 ^= x3; x2 ^= x1
            let t0 = ~x0 & x1, t1 = ~x1 & x2, t2 = ~x2 & x3, t3 = ~x3 & x4, t4 = ~x4 & x0
            x0 ^= t1; x1 ^= t2; x2 ^= t3; x3 ^= t4; x4 ^= t0
            x1 ^= x0; x0 ^= x4; x3 ^= x2; x2 = ~x2
            x0 ^= Self.ror(x0, 19) ^ Self.ror(x0, 28)
            x1 ^= Self.ror(x1, 61) ^ Self.ror(x1, 39)
            x2 ^= Self.ror(x2, 1) ^ Self.ror(x2, 6)
            x3 ^= Self.ror(x3, 10) ^ Self.ror(x3, 17)
            x4 ^= Self.ror(x4, 7) ^ Self.ror(x4, 41)
        }
    }

    @inline(__always) private static func ror(_ x: UInt64, _ n: UInt64) -> UInt64 {
        (x >> n) | (x << (64 - n))
    }

    @inline(__always) private static func padding(_ bytes: Int) -> UInt64 {
        0x80 << (56 - 8 * UInt64(bytes))
    }

    @inline(__always) private static func byteMask(_ n: Int) -> UInt64 {
        var x: UInt64 = 0
        for i in 0..<n { x |= 0xFF << (56 - 8 * UInt64(i)) }
        return x
    }

    @inline(__always) private static func load(_ bytes: [UInt8], _ at: Int) -> UInt64 {
        loadVar(bytes, at, 8)
    }

    @inline(__always) private static func loadVar(_ bytes: [UInt8], _ at: Int, _ n: Int) -> UInt64 {
        var x: UInt64 = 0
        for i in 0..<n { x |= UInt64(bytes[at + i]) << (56 - 8 * UInt64(i)) }
        return x
    }

    @inline(__always) private static func store(_ x: UInt64, into out: inout [UInt8], at: Int) {
        storeVar(x, into: &out, at: at, count: 8)
    }

    @inline(__always) private static func storeVar(_ x: UInt64, into out: inout [UInt8], at: Int, count: Int) {
        for i in 0..<count { out[at + i] = UInt8(truncatingIfNeeded: x >> (56 - 8 * UInt64(i))) }
    }
}
