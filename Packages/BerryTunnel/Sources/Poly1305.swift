import Foundation

/// The Poly1305 one-time authenticator of RFC 8439 section 2.5.
///
/// OpenSSH's chacha20-poly1305@openssh.com applies Poly1305 to the
/// ciphertext alone, not to the padded, length-suffixed input of RFC 8439's
/// AEAD construction, so the system `ChaChaPoly` cannot check its tag and
/// neither CryptoKit nor swift-crypto exposes Poly1305 on its own.
///
/// This is the 32-bit "donna" formulation: the accumulator and `r` in five
/// 26-bit limbs, products in 64 bits, and a final reduction by masking
/// rather than branching, so the running time depends only on the message
/// length. Checked against every RFC 8439 vector with a distinct case and
/// against the system ChaChaPoly tag (Poly1305Tests).
enum Poly1305 {
    static let keyLength = 32
    static let tagLength = 16

    static func tag(for message: UnsafeRawBufferPointer, key: UnsafeRawBufferPointer) -> [UInt8] {
        precondition(key.count == keyLength, "Poly1305 takes a 32-byte one-time key")
        let mask26: UInt32 = 0x3FF_FFFF

        // r, clamped as section 2.5.1 requires.
        let r0 = load32(key, 0) & 0x3FF_FFFF
        let r1 = (load32(key, 3) >> 2) & 0x3FF_FF03
        let r2 = (load32(key, 6) >> 4) & 0x3FF_C0FF
        let r3 = (load32(key, 9) >> 6) & 0x3F0_3FFF
        let r4 = (load32(key, 12) >> 8) & 0x00F_FFFF
        let s1 = UInt64(r1) * 5, s2 = UInt64(r2) * 5, s3 = UInt64(r3) * 5, s4 = UInt64(r4) * 5
        let (w0, w1, w2, w3, w4) = (UInt64(r0), UInt64(r1), UInt64(r2), UInt64(r3), UInt64(r4))

        var h0: UInt32 = 0, h1: UInt32 = 0, h2: UInt32 = 0, h3: UInt32 = 0, h4: UInt32 = 0

        var block = [UInt8](repeating: 0, count: 16)
        defer { wipe(&block) }
        var offset = 0
        while offset < message.count {
            let length = min(16, message.count - offset)
            // A full block gets the 2^128 bit through `hibit`; a final short
            // block gets a 0x01 byte after its data instead (section 2.5.1).
            let hibit: UInt32
            if length == 16 {
                for index in 0..<16 { block[index] = message[offset + index] }
                hibit = 1 << 24
            } else {
                for index in 0..<16 {
                    block[index] = index < length ? message[offset + index] : (index == length ? 1 : 0)
                }
                hibit = 0
            }
            offset += length

            block.withUnsafeBytes { m in
                h0 &+= load32(m, 0) & mask26
                h1 &+= (load32(m, 3) >> 2) & mask26
                h2 &+= (load32(m, 6) >> 4) & mask26
                h3 &+= (load32(m, 9) >> 6) & mask26
                h4 &+= (load32(m, 12) >> 8) | hibit
            }

            let (a0, a1, a2, a3, a4) = (UInt64(h0), UInt64(h1), UInt64(h2), UInt64(h3), UInt64(h4))
            let d0 = a0 * w0 + a1 * s4 + a2 * s3 + a3 * s2 + a4 * s1
            var d1 = a0 * w1 + a1 * w0 + a2 * s4 + a3 * s3 + a4 * s2
            var d2 = a0 * w2 + a1 * w1 + a2 * w0 + a3 * s4 + a4 * s3
            var d3 = a0 * w3 + a1 * w2 + a2 * w1 + a3 * w0 + a4 * s4
            var d4 = a0 * w4 + a1 * w3 + a2 * w2 + a3 * w1 + a4 * w0

            var carry = d0 >> 26
            h0 = UInt32(truncatingIfNeeded: d0) & mask26
            d1 += carry; carry = d1 >> 26; h1 = UInt32(truncatingIfNeeded: d1) & mask26
            d2 += carry; carry = d2 >> 26; h2 = UInt32(truncatingIfNeeded: d2) & mask26
            d3 += carry; carry = d3 >> 26; h3 = UInt32(truncatingIfNeeded: d3) & mask26
            d4 += carry; carry = d4 >> 26; h4 = UInt32(truncatingIfNeeded: d4) & mask26
            h0 &+= UInt32(truncatingIfNeeded: carry) &* 5
            let c = h0 >> 26
            h0 &= mask26
            h1 &+= c
        }

        // Full carry propagation.
        var c = h1 >> 26; h1 &= mask26
        h2 &+= c; c = h2 >> 26; h2 &= mask26
        h3 &+= c; c = h3 >> 26; h3 &= mask26
        h4 &+= c; c = h4 >> 26; h4 &= mask26
        h0 &+= c &* 5; c = h0 >> 26; h0 &= mask26
        h1 &+= c

        // g = h + 5 - 2^130; keep g when it did not go negative (h >= p).
        var g0 = h0 &+ 5; c = g0 >> 26; g0 &= mask26
        var g1 = h1 &+ c; c = g1 >> 26; g1 &= mask26
        var g2 = h2 &+ c; c = g2 >> 26; g2 &= mask26
        var g3 = h3 &+ c; c = g3 >> 26; g3 &= mask26
        var g4 = h4 &+ c &- (1 << 26)
        var select = (g4 >> 31) &- 1  // All ones when g4 did not borrow.
        g0 &= select; g1 &= select; g2 &= select; g3 &= select; g4 &= select
        select = ~select
        h0 = (h0 & select) | g0
        h1 = (h1 & select) | g1
        h2 = (h2 & select) | g2
        h3 = (h3 & select) | g3
        h4 = (h4 & select) | g4

        // h mod 2^128 in four 32-bit words, then + s mod 2^128.
        let t0 = h0 | (h1 << 26)
        let t1 = (h1 >> 6) | (h2 << 20)
        let t2 = (h2 >> 12) | (h3 << 14)
        let t3 = (h3 >> 18) | (h4 << 8)
        var f = UInt64(t0) + UInt64(load32(key, 16))
        let o0 = UInt32(truncatingIfNeeded: f)
        f = UInt64(t1) + UInt64(load32(key, 20)) + (f >> 32)
        let o1 = UInt32(truncatingIfNeeded: f)
        f = UInt64(t2) + UInt64(load32(key, 24)) + (f >> 32)
        let o2 = UInt32(truncatingIfNeeded: f)
        f = UInt64(t3) + UInt64(load32(key, 28)) + (f >> 32)
        let o3 = UInt32(truncatingIfNeeded: f)

        return [o0, o1, o2, o3].flatMap { word in (0..<4).map { UInt8(truncatingIfNeeded: word >> (8 * $0)) } }
    }

    /// Little-endian 32-bit load at `offset`.
    private static func load32(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8
            | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
    }
}
