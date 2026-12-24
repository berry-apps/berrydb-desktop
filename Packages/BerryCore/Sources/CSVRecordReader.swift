import Foundation

/// Reads the records of a CSV file part by part. What it holds at a time is a
/// part of the file, or its longest record up to `recordByteLimit`.
///
/// The file is read with `read` rather than mapped into memory: when another
/// program cuts off a mapped file, reading behind its new end stops the app.
final class CSVRecordReader {
    /// The longest statement of SQL Server at its usual packet size
    /// (https://learn.microsoft.com/en-us/sql/sql-server/maximum-capacity-specifications-for-sql-server).
    /// Behind a quote that nothing closes, the rest of a file is one record.
    static let recordByteLimit = 256 * 1024 * 1024

    private(set) var encoding: CSVFile.Encoding
    /// Whether a byte order mark names the encoding.
    let isMarked: Bool
    private(set) var delimiter: Character
    /// The line a quote opens on that nothing closes, once the end is read.
    private(set) var openQuoteLine: Int?

    private let file: FileHandle
    private let partSize: Int
    private let recordByteLimit: Int
    private var isAtEnd = false
    /// Read and not decoded: the start of a character that goes on in the
    /// next part.
    private var undecoded: Data
    /// UTF-8 text behind the last whole record.
    private var text: [UInt8] = []
    private var position = CSVParser.Position()
    private var waiting: ArraySlice<CSVParser.Record> = []

    /// A byte order mark wins over `encoding`. Without a `delimiter` the
    /// file's own is found.
    init(
        _ url: URL, encoding: CSVFile.Encoding, delimiter: Character?, partSize: Int = 1 << 18,
        recordByteLimit: Int = CSVRecordReader.recordByteLimit
    ) throws {
        file = try FileHandle(forReadingFrom: url)
        self.partSize = partSize
        self.recordByteLimit = recordByteLimit
        undecoded = try file.read(upToCount: max(partSize, 4)) ?? Data()
        let mark = CSVFile.Encoding.marks.first { [undecoded] in undecoded.starts(with: $0.bytes) }
        isMarked = mark != nil
        self.encoding = mark?.encoding ?? encoding
        self.delimiter = delimiter ?? CSVFile.delimiters[0]
        undecoded.removeFirst(mark?.bytes.count ?? 0)
        // UTF-16 without its mark, which is valid UTF-8 as long as every
        // letter is ASCII. Half of such a letter is zero.
        if self.encoding == .utf8, undecoded.prefix(2).contains(0) {
            guard undecoded.prefix(2).contains(where: { $0 != 0 }) else { throw CSVFile.UndecodableText(line: 1) }
            self.encoding = undecoded.first == 0 ? .utf16BigEndian : .utf16LittleEndian
        }
        try decode()
        let found = text.withUnsafeBufferPointer { CSVFile.delimiter(of: $0) }
        self.delimiter = delimiter ?? found.delimiter
        text.removeFirst(found.hintLength)
        if found.hintLength > 0 { position.line = 2 }
    }

    func next() throws -> CSVParser.Record? {
        while waiting.isEmpty {
            waiting = []
            guard try readPart({ waiting.append($0) }) else { return nil }
        }
        return waiting.popFirst()
    }

    /// Hands on the records that end in the next part of the file. False once
    /// there is none.
    func readPart(_ onRecord: (CSVParser.Record) -> Void) throws -> Bool {
        guard !isAtEnd else { return false }
        // As much again as waits already: a record longer than a part would
        // otherwise be looked through once for each of its parts.
        let part = try autoreleasepool { try file.read(upToCount: max(partSize, text.count)) } ?? Data()
        isAtEnd = part.isEmpty
        undecoded.append(part)
        try decode()
        let parsed = text.withUnsafeBufferPointer {
            CSVParser.parse($0[...], delimiter: CSVParser.byte(delimiter), from: &position, isEnd: isAtEnd, onRecord)
        }
        text.removeFirst(parsed.end)
        openQuoteLine = parsed.openQuoteLine
        if !isAtEnd, text.count > recordByteLimit { throw CSVFile.RecordTooLong(line: position.line) }
        return true
    }

    private func decode() throws {
        let whole = isAtEnd ? undecoded.count : encoding.wholeCharacters(in: undecoded)
        guard let decoded = encoding.decode(undecoded.prefix(whole)) else {
            throw CSVFile.UndecodableText(line: firstUndecodableLine())
        }
        text += decoded.utf8
        undecoded = Data(undecoded.dropFirst(whole))
    }

    private func firstUndecodableLine() -> Int {
        func readable(_ length: Int) -> String? {
            let start = undecoded.prefix(length)
            return encoding.decode(start.prefix(encoding.wholeCharacters(in: start)))
        }
        var good = 0, bad = undecoded.count
        while bad - good > 1 {
            let middle = (good + bad) / 2
            if readable(middle) == nil { bad = middle } else { good = middle }
        }
        let read = text + Array((readable(good) ?? "").utf8)
        return read.withUnsafeBufferPointer { bytes in
            bytes.indices.reduce(position.line) { $0 + (CSVParser.endsLine(bytes, at: $1, end: bytes.count) ? 1 : 0) }
        }
    }
}

extension CSVFile.Encoding {
    static let marks: [(bytes: [UInt8], encoding: Self)] = [
        ([0xEF, 0xBB, 0xBF], .utf8), ([0xFF, 0xFE], .utf16LittleEndian), ([0xFE, 0xFF], .utf16BigEndian),
    ]

    fileprivate func decode(_ data: Data) -> String? {
        // Foundation leaves out a last byte that is half a unit.
        if self == .utf16LittleEndian || self == .utf16BigEndian, !data.count.isMultiple(of: 2) { return nil }
        let encoding: String.Encoding = switch self {
        case .utf8: .utf8
        case .utf16LittleEndian: .utf16LittleEndian
        case .utf16BigEndian: .utf16BigEndian
        case .windows1252: .windowsCP1252
        case .macRoman: .macOSRoman
        }
        return String(data: data, encoding: encoding)
    }

    /// The length of `data` without a character at its end that is cut off.
    fileprivate func wholeCharacters(in data: Data) -> Int {
        let bytes = data.suffix(4)
        switch self {
        case .windows1252, .macRoman:
            return data.count
        case .utf8:
            guard let lead = bytes.lastIndex(where: { $0 & 0xC0 != 0x80 }) else { return data.count }
            let length = switch bytes[lead] {
            case 0xF0...: 4
            case 0xE0...: 3
            case 0xC0...: 2
            default: 1
            }
            return data.endIndex - lead < length ? lead - data.startIndex : data.count
        case .utf16LittleEndian, .utf16BigEndian:
            let units = data.count & ~1
            guard units >= 2 else { return units }
            // The first half of a pair has its second in the next unit.
            let last = data.startIndex + units - (self == .utf16LittleEndian ? 1 : 2)
            return data[last] & 0xFC == 0xD8 ? units - 2 : units
        }
    }
}
