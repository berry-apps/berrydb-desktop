import Foundation
import zlib

/// Writes a zip archive front to back, so that it can go into a file that is
/// only appended to: each entry is deflated as its bytes arrive, and its
/// checksum and sizes follow it in a data descriptor (general purpose bit 3,
/// section 4.3.9 of the format description,
/// https://pkware.cachefly.net/webdocs/casestudies/APPNOTE.TXT). Nothing of
/// an entry is kept but its place in the directory.
///
/// The archive has no Zip64 records, so an entry and the whole file stop at
/// 4 GiB; `ZipWriter.TooLarge` is thrown instead of writing sizes that have
/// wrapped around.
///
/// An archive holds at most 65,535 entries, more stop the program in
/// `finish`, and nothing may be written after `finish`.
public struct ZipWriter {
    /// An entry or the archive would reach 4 GiB.
    public struct TooLarge: Error {}
    /// zlib refused to deflate an entry.
    public struct CompressionFailed: Error {}

    private struct Entry {
        let name: [UInt8]
        let offset: UInt32
        var checksum: UInt = 0
        var size: UInt64 = 0
        var compressedSize: UInt64 = 0
    }

    /// 2.0, the version that reads deflated entries.
    private static let version: UInt16 = 20
    private static let sizesFollowData: UInt16 = 1 << 3
    private static let deflated: UInt16 = 8
    /// 1 January 1980, the earliest day the format can name. The time of
    /// writing would make two exports of the same rows differ.
    private static let day: UInt16 = 0x0021

    private var entries: [Entry] = []
    private var open: (entry: Entry, deflater: Deflater)?
    private var written: UInt64 = 0

    public init() {}

    /// Starts an entry; a previous one is ended first. The bytes of the
    /// archive are appended to `output`, here and in the calls that follow.
    public mutating func begin(_ name: String, into output: inout Data) throws {
        try endEntry(into: &output)
        let entry = Entry(name: Array(name.utf8), offset: try Self.field(written))
        var header = Data()
        header.append(littleEndian: UInt32(0x0403_4B50))
        appendCommonFields(of: entry, to: &header)
        header.append(littleEndian: UInt16(entry.name.count))
        header.append(littleEndian: UInt16(0))
        header.append(contentsOf: entry.name)
        emit(header, into: &output)
        open = (entry, try Deflater())
    }

    /// Adds bytes to the open entry; without one they are dropped.
    public mutating func write(_ bytes: [UInt8], into output: inout Data) throws {
        guard var entry = open?.entry, let deflater = open?.deflater, !bytes.isEmpty else { return }
        entry.checksum = bytes.withUnsafeBufferPointer { crc32(entry.checksum, $0.baseAddress, uInt($0.count)) }
        entry.size += UInt64(bytes.count)
        _ = try Self.field(entry.size)
        let before = output.count
        try deflater.deflate(bytes, finish: false, into: &output)
        entry.compressedSize += UInt64(output.count - before)
        written += UInt64(output.count - before)
        open = (entry, deflater)
    }

    /// Ends the open entry and writes the directory.
    public mutating func finish(into output: inout Data) throws {
        try endEntry(into: &output)
        let start = try Self.field(written)
        var directory = Data()
        for entry in entries {
            directory.append(littleEndian: UInt32(0x0201_4B50))
            directory.append(littleEndian: Self.version)
            appendCommonFields(of: entry, to: &directory)
            directory.append(littleEndian: UInt16(entry.name.count))
            // No extra field and no comment, on disk 0, no attributes.
            directory.append(contentsOf: [UInt8](repeating: 0, count: 12))
            directory.append(littleEndian: entry.offset)
            directory.append(contentsOf: entry.name)
        }
        let size = UInt32(directory.count)
        directory.append(littleEndian: UInt32(0x0605_4B50))
        directory.append(littleEndian: UInt32(0))
        directory.append(littleEndian: UInt16(entries.count))
        directory.append(littleEndian: UInt16(entries.count))
        directory.append(littleEndian: size)
        directory.append(littleEndian: start)
        directory.append(littleEndian: UInt16(0))
        emit(directory, into: &output)
    }

    private mutating func endEntry(into output: inout Data) throws {
        guard var entry = open?.entry, let deflater = open?.deflater else { return }
        open = nil
        let before = output.count
        try deflater.deflate([], finish: true, into: &output)
        entry.compressedSize += UInt64(output.count - before)
        written += UInt64(output.count - before)
        var descriptor = Data()
        descriptor.append(littleEndian: UInt32(0x0807_4B50))
        descriptor.append(littleEndian: UInt32(truncatingIfNeeded: entry.checksum))
        descriptor.append(littleEndian: try Self.field(entry.compressedSize))
        descriptor.append(littleEndian: try Self.field(entry.size))
        emit(descriptor, into: &output)
        entries.append(entry)
    }

    /// The fields a local header and a directory record share. Both carry
    /// the checksum and the sizes; in the local header they are zero, as the
    /// entry has not been read yet.
    private func appendCommonFields(of entry: Entry, to data: inout Data) {
        data.append(littleEndian: Self.version)
        data.append(littleEndian: Self.sizesFollowData)
        data.append(littleEndian: Self.deflated)
        data.append(littleEndian: UInt16(0))
        data.append(littleEndian: Self.day)
        data.append(littleEndian: UInt32(truncatingIfNeeded: entry.checksum))
        data.append(littleEndian: UInt32(truncatingIfNeeded: entry.compressedSize))
        data.append(littleEndian: UInt32(truncatingIfNeeded: entry.size))
    }

    private mutating func emit(_ data: Data, into output: inout Data) {
        output.append(data)
        written += UInt64(data.count)
    }

    /// A size or an offset as the format stores it. The largest value marks
    /// a Zip64 record, which this archive does not have.
    private static func field(_ value: UInt64) throws -> UInt32 {
        guard value < UInt64(UInt32.max) else { throw TooLarge() }
        return UInt32(value)
    }
}

/// One deflate stream of the system's zlib. The stream is allocated and
/// not a stored property: zlib keeps a pointer back to it and refuses a call
/// on a copy at another address (`deflateStateCheck` in deflate.c).
final class Deflater {
    private let stream = UnsafeMutablePointer<z_stream>.allocate(capacity: 1)
    private var buffer = [UInt8](repeating: 0, count: 64 * 1024)

    /// Negative window bits: no zlib header or trailer, as a zip entry holds
    /// the bare stream. 16 more than the window size writes a gzip member.
    init(windowBits: Int32 = -MAX_WBITS) throws {
        stream.initialize(to: z_stream())
        let status = deflateInit2_(
            stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, windowBits, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard status == Z_OK else {
            stream.deallocate()
            throw ZipWriter.CompressionFailed()
        }
    }

    deinit {
        deflateEnd(stream)
        stream.deallocate()
    }

    func deflate(_ input: [UInt8], finish: Bool, into output: inout Data) throws {
        try input.withUnsafeBufferPointer { bytes in
            stream.pointee.next_in = UnsafeMutablePointer(mutating: bytes.baseAddress)
            stream.pointee.avail_in = uInt(bytes.count)
            defer { stream.pointee.next_in = nil }
            while true {
                let status = buffer.withUnsafeMutableBufferPointer { space -> Int32 in
                    stream.pointee.next_out = space.baseAddress
                    stream.pointee.avail_out = uInt(space.count)
                    return zlib.deflate(stream, finish ? Z_FINISH : Z_NO_FLUSH)
                }
                let produced = buffer.count - Int(stream.pointee.avail_out)
                output.append(contentsOf: buffer[..<produced])
                // Z_BUF_ERROR only says that there was nothing to do.
                guard status == Z_OK || status == Z_STREAM_END || status == Z_BUF_ERROR else {
                    throw ZipWriter.CompressionFailed()
                }
                if status == Z_STREAM_END { return }
                if stream.pointee.avail_out > 0, !finish || status == Z_BUF_ERROR { return }
            }
        }
    }
}

extension Data {
    mutating func append<Value: FixedWidthInteger>(littleEndian value: Value) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
