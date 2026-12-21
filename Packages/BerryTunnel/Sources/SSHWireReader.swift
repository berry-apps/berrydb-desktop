import Foundation

/// Reads SSH binary encodings (RFC 4251 section 5) from borrowed bytes.
///
/// Key files come from the user's disk: every length is checked against the
/// bytes that remain before anything is read, and nothing is copied, so a
/// length field claiming gigabytes fails without allocating. Results are
/// views into the same memory and valid only while it is.
struct SSHWireReader {
    private let bytes: UnsafeRawBufferPointer
    private var offset = 0

    init(_ bytes: UnsafeRawBufferPointer) {
        self.bytes = bytes
    }

    var remaining: Int { bytes.count - offset }
    var isAtEnd: Bool { offset == bytes.count }

    mutating func readBytes(_ count: Int) throws -> UnsafeRawBufferPointer {
        guard count >= 0, count <= remaining else { throw SSHKeyError.malformed }
        defer { offset += count }
        return UnsafeRawBufferPointer(rebasing: bytes[offset..<offset + count])
    }

    mutating func readUInt32() throws -> UInt32 {
        try readBytes(4).reduce(0) { $0 << 8 | UInt32($1) }
    }

    /// `string`: a uint32 length, then that many bytes.
    mutating func readString() throws -> UnsafeRawBufferPointer {
        let length = try readUInt32()
        guard length <= remaining else { throw SSHKeyError.malformed }
        return try readBytes(Int(length))
    }

    /// A `string` holding a name (an algorithm, a key type or a curve).
    /// OpenSSH reads these with `sshbuf_get_cstring`, which refuses an
    /// embedded NUL; they are ASCII in practice and limited here to 256 bytes.
    mutating func readName() throws -> String {
        let raw = try readString()
        guard raw.count <= 256, !raw.contains(0), let name = String(bytes: raw, encoding: .utf8) else {
            throw SSHKeyError.malformed
        }
        return name
    }

    /// `mpint` holding a non-negative integer, returned as its magnitude
    /// without leading zero bytes. Mirrors `sshbuf_get_bignum2_bytes_direct`
    /// in OpenSSH 10.6: a set top bit (a negative number) is refused, as is
    /// anything longer than 16384 bits plus one leading zero byte.
    mutating func readMPInt() throws -> UnsafeRawBufferPointer {
        let raw = try readString()
        if let first = raw.first, first & 0x80 != 0 { throw SSHKeyError.malformed }
        let maximum = 16384 / 8
        guard raw.count <= maximum + 1, raw.count < maximum + 1 || raw.first == 0 else {
            throw SSHKeyError.malformed
        }
        return UnsafeRawBufferPointer(rebasing: raw.drop { $0 == 0 })
    }
}
