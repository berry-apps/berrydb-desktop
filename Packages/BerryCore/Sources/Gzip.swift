import CryptoKit
import Foundation
import zlib

/// Reads a text file line by line or in chunks, plain or compressed with
/// gzip (RFC 1952, https://www.rfc-editor.org/rfc/rfc1952). No more than one
/// chunk, or one line, is held. A compressed file that is damaged or cut
/// short throws `BackupFileError.damaged`: each part of it ends with a
/// checksum and its length, which zlib compares.
public final class ScriptFile {
    public let isCompressed: Bool
    /// Whether this app compressed it.
    let isPackedByApp: Bool
    private let file: FileHandle
    private let size: UInt64
    private var inflater: Inflater?
    /// Text that was read and not handed out yet.
    private var ahead = Data()
    private static let chunkSize = 65536

    public init(_ url: URL) throws {
        file = try FileHandle(forReadingFrom: url)
        let start = try file.read(upToCount: 10 + CheckedFileWriter.comment.count) ?? Data()
        isCompressed = start.starts(with: [0x1F, 0x8B])
        let hasComment = start.dropFirst(3).first == 0x10
        isPackedByApp = isCompressed && hasComment && Data(start.dropFirst(10)) == CheckedFileWriter.comment
        size = try file.seekToEnd()
        try file.seek(toOffset: 0)
        if isCompressed { inflater = try Inflater() }
    }

    deinit { try? file.close() }

    /// False for a file that cannot be read as well.
    static func isCompressed(_ url: URL) -> Bool { (try? ScriptFile(url))?.isCompressed == true }

    /// How much of the file was read, from 0 to 1.
    var fractionRead: Double {
        guard size > 0, let offset = try? file.offset() else { return 1 }
        return min(1, Double(offset) / Double(size))
    }

    /// The next bytes of the text, at most `count`; empty only at the end.
    func read(upToCount count: Int = chunkSize) throws -> Data {
        if ahead.isEmpty { ahead = try chunk(upToCount: count) }
        let part = ahead.prefix(count)
        ahead = ahead.dropFirst(count)
        return Data(part)
    }

    /// The first `count` bytes of what is left, which stay to be read.
    func peek(_ count: Int) throws -> Data {
        while ahead.count < count {
            let more = try chunk(upToCount: Self.chunkSize)
            if more.isEmpty { break }
            ahead.append(more)
        }
        return Data(ahead.prefix(count))
    }

    /// The next line without its line feed, nil at the end.
    public func nextLine() throws -> Data? {
        var line = Data()
        while true {
            if ahead.isEmpty { ahead = try chunk(upToCount: Self.chunkSize) }
            if ahead.isEmpty { return line.isEmpty ? nil : line }
            if let end = ahead.firstIndex(of: UInt8(ascii: "\n")) {
                line.append(ahead[..<end])
                ahead = ahead[(end + 1)...]
                return line
            }
            line.append(ahead)
            ahead = Data()
        }
    }

    private func chunk(upToCount count: Int) throws -> Data {
        // FileHandle hands out autoreleased data, which a long loop would
        // otherwise keep until it ends.
        func next() throws -> Data { try autoreleasepool { try file.read(upToCount: count) ?? Data() } }
        guard let inflater else { return try next() }
        return try inflater.next(input: next)
    }
}

/// The members of a gzip file, one after the other.
private final class Inflater {
    private let stream = UnsafeMutablePointer<z_stream>.allocate(capacity: 1)
    private var output = [UInt8](repeating: 0, count: 64 * 1024)
    private var input: [UInt8] = []
    private var used = 0
    private var isBetweenMembers = false

    init() throws {
        stream.initialize(to: z_stream())
        // 16 more than the window size reads the gzip header and trailer.
        let status = inflateInit2_(stream, MAX_WBITS + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        // `deinit` runs for this error too, and frees the stream.
        guard status == Z_OK else { throw BackupFileError.damaged }
    }

    deinit {
        inflateEnd(stream)
        stream.deallocate()
    }

    /// The next part of the text, empty at the end. `input` hands out the
    /// file.
    func next(input more: () throws -> Data) throws -> Data {
        while true {
            if used == input.count {
                input = [UInt8](try more())
                used = 0
            }
            if isBetweenMembers {
                // gzip passes over zeros after a member, which fill up a
                // block of a tape.
                while used < input.count, input[used] == 0 { used += 1 }
                if input.isEmpty { return Data() }
                if used == input.count { continue }
                guard inflateReset(stream) == Z_OK else { throw BackupFileError.damaged }
                isBetweenMembers = false
            }
            let isAtEnd = input.isEmpty
            var status = Z_OK
            let produced = input.withUnsafeBufferPointer { bytes in
                output.withUnsafeMutableBufferPointer { space in
                    stream.pointee.next_in = bytes.baseAddress.map { UnsafeMutablePointer(mutating: $0 + used) }
                    stream.pointee.avail_in = uInt(bytes.count - used)
                    stream.pointee.next_out = space.baseAddress
                    stream.pointee.avail_out = uInt(space.count)
                    status = inflate(stream, Z_NO_FLUSH)
                    return space.count - Int(stream.pointee.avail_out)
                }
            }
            used = input.count - Int(stream.pointee.avail_in)
            guard status == Z_OK || status == Z_STREAM_END || status == Z_BUF_ERROR else { throw BackupFileError.damaged }
            isBetweenMembers = status == Z_STREAM_END
            if produced > 0 { return Data(output[..<produced]) }
            if isAtEnd, !isBetweenMembers { throw BackupFileError.damaged }
        }
    }
}

/// Writes a file, plain or as one gzip member, and keeps the checksum of what
/// it stores.
public final class CheckedFileWriter {
    private let file: FileHandle
    private let deflater: Deflater?
    private var hash = SHA256()
    private var waiting = Data()
    private var hasHeader = false

    /// The comment in the header of a gzip member
    /// (https://www.rfc-editor.org/rfc/rfc1952#section-2.3). It tells a backup
    /// that was cut off from one that another program compressed, of which
    /// the end cannot be read either.
    static let comment = Data("BerryDB\0".utf8)

    /// Replaces a file that is there.
    public init(_ url: URL, isCompressed: Bool) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        file = try FileHandle(forWritingTo: url)
        deflater = isCompressed ? try Deflater(windowBits: MAX_WBITS + 16) : nil
    }

    deinit { try? file.close() }

    public func write(_ text: Data) throws {
        waiting.append(text)
        if waiting.count >= 65536 { try store(isLast: false) }
    }

    /// - Returns: the SHA-256 of the file, in hexadecimal digits.
    public func finish() throws -> String {
        try store(isLast: true)
        try file.close()
        return hash.finalize().hexadecimal
    }

    private func store(isLast: Bool) throws {
        var stored = waiting
        waiting = Data()
        if let deflater {
            let text = [UInt8](stored)
            stored = Data()
            try deflater.deflate(text, finish: isLast, into: &stored)
            // zlib starts with a header of ten bytes. The fourth says what
            // follows it.
            if !hasHeader, stored.count >= 10 {
                stored[3] |= 0x10
                stored.insert(contentsOf: Self.comment, at: 10)
                hasHeader = true
            }
        }
        hash.update(data: stored)
        if !stored.isEmpty { try file.write(contentsOf: stored) }
    }

    /// The SHA-256 of the file at `url` as it is stored, read a chunk at a
    /// time. Ends with an error when its task is cancelled.
    public static func checksum(of url: URL, didRead: (Int) -> Void = { _ in }) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while case let chunk = try autoreleasepool(invoking: { try file.read(upToCount: 1 << 18) ?? Data() }), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
            didRead(chunk.count)
        }
        return hash.finalize().hexadecimal
    }

    /// `text` as a gzip member that holds it as it is, so that it can be read
    /// from the end of a file without unpacking what comes before. It is one
    /// stored block, which takes up to 65535 bytes
    /// (https://www.rfc-editor.org/rfc/rfc1951#section-3.2.4).
    static func storedMember(_ text: Data) -> Data {
        precondition(text.count <= Int(UInt16.max))
        var member = Data([0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 255, 1])
        member.append(littleEndian: UInt16(text.count))
        member.append(littleEndian: ~UInt16(text.count))
        member.append(text)
        let checksum = [UInt8](text).withUnsafeBufferPointer { crc32(0, $0.baseAddress, uInt($0.count)) }
        member.append(littleEndian: UInt32(truncatingIfNeeded: checksum))
        member.append(littleEndian: UInt32(text.count))
        return member
    }
}

extension SHA256.Digest {
    var hexadecimal: String { map { String(format: "%02x", $0) }.joined() }
}
