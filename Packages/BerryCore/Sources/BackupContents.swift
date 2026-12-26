import BerryDriverKit
import CryptoKit
import Foundation

/// What a backup holds, in its own words. The last three lines of a `.sql`
/// backup are
///
///     -- BerryDB contents: {"database":"shop",…}
///     -- BerryDB checksum: sha256=…; bytes=…
///     -- BerryDB backup complete
///
/// The checksum is of all text before its line. In a compressed backup these
/// lines are a gzip member of their own that is not compressed, so a list of
/// backups reads them without unpacking the file.
public struct BackupContents: Codable, Equatable, Sendable {
    public var database: String?
    public var hasStructure: Bool
    public var hasData: Bool
    public var objects: Int
    /// The first of what the file does not hold; `leftOutCount` is all.
    public var leftOut: [SchemaDump.LeftOut]
    public var leftOutCount: Int
    /// Tables that are not from the same moment as the others, though the
    /// backup is.
    public var withoutTransactions: [String]

    public init(
        database: String?, hasStructure: Bool, hasData: Bool, objects: Int, leftOut: [SchemaDump.LeftOut] = [],
        withoutTransactions: [String] = []
    ) {
        self.database = database
        self.hasStructure = hasStructure
        self.hasData = hasData
        self.objects = objects
        self.leftOut = leftOut
        self.leftOutCount = leftOut.count
        self.withoutTransactions = withoutTransactions
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        database = try values.decodeIfPresent(String.self, forKey: .database)
        hasStructure = try values.decode(Bool.self, forKey: .hasStructure)
        hasData = try values.decode(Bool.self, forKey: .hasData)
        objects = try values.decode(Int.self, forKey: .objects)
        leftOutCount = try values.decode(Int.self, forKey: .leftOutCount)
        // A later version can know reasons that this one does not.
        leftOut = (try? values.decode([SchemaDump.LeftOut].self, forKey: .leftOut)) ?? []
        withoutTransactions = (try? values.decode([String].self, forKey: .withoutTransactions)) ?? []
    }

    /// The line without its line feed, its lists cut so that it fits into
    /// `BackupFileEnd.length`.
    func line() throws -> String {
        var shown = self
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        while true {
            let json = try encoder.encode(shown)
            if json.count <= 48000 || (shown.leftOut.isEmpty && shown.withoutTransactions.isEmpty && shown.database == nil) {
                return BackupFileEnd.contentsStart + String(decoding: json, as: UTF8.self)
            }
            if shown.leftOut.isEmpty, shown.withoutTransactions.isEmpty { shown.database = nil }
            shown.leftOut = Array(shown.leftOut.prefix(shown.leftOut.count / 2))
            shown.withoutTransactions = Array(shown.withoutTransactions.prefix(shown.withoutTransactions.count / 2))
        }
    }
}

/// The last lines of a `.sql` backup.
struct BackupFileEnd {
    static let contentsStart = "-- BerryDB contents: "
    static let checksumStart = "-- BerryDB checksum: "
    /// Read from the end of a file to find them.
    private static let length: UInt64 = 65536

    private(set) var isComplete = false
    private(set) var contents: BackupContents?

    /// Reads the end of the file at `url` as it is stored.
    init(of url: URL) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let isCompressed = try file.read(upToCount: 2) == Data([0x1F, 0x8B])
        let size = try file.seekToEnd()
        try file.seek(toOffset: size - min(size, Self.length))
        var end = try file.readToEnd() ?? Data()
        // The checksum and the length of the last gzip member.
        if isCompressed { end = Data(end.dropLast(8)) }
        // A name can hold the other characters that end a line for Unicode.
        let lines = String(decoding: end, as: UTF8.self).split { $0 == "\n" || $0 == "\r\n" }
        isComplete = lines.last?.trimmingCharacters(in: .whitespaces) == BackupFileHeader.endLine
        guard isComplete, let line = lines.last(where: { $0.contains(Self.contentsStart) }),
              let start = line.range(of: Self.contentsStart) else { return }
        contents = try? JSONDecoder().decode(BackupContents.self, from: Data(line[start.upperBound...].utf8))
    }

    /// The last two lines, for text with this checksum.
    static func seal(_ hash: SHA256, bytes: Int) -> Data {
        Data("\(checksumStart)sha256=\(hash.finalize().hexadecimal); bytes=\(bytes)\n\(BackupFileHeader.endLine)\n".utf8)
    }

    /// Ends the backup whose text is in `file`, and compresses it when it is
    /// to be. The text is read once more for that, which can be stopped.
    static func write(_ contents: BackupContents, to file: URL, isCompressed: Bool) throws {
        let packed = file.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).partial")
        defer { try? FileManager.default.removeItem(at: packed) }
        let writer = isCompressed ? try CheckedFileWriter(packed, isCompressed: true) : nil
        let text = try ScriptFile(file)
        var hash = SHA256()
        var bytes = 0
        while case let chunk = try text.read(), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
            bytes += chunk.count
            try writer?.write(chunk)
        }
        _ = try writer?.finish()
        let line = Data((try contents.line() + "\n").utf8)
        hash.update(data: line)
        let end = line + seal(hash, bytes: bytes + line.count)
        let output = try FileHandle(forWritingTo: isCompressed ? packed : file)
        defer { try? output.close() }
        try output.seekToEnd()
        try output.write(contentsOf: isCompressed ? CheckedFileWriter.storedMember(end) : end)
        try output.close()
        if isCompressed { _ = try FileManager.default.replaceItemAt(file, withItemAt: packed) }
    }
}

/// Reads a backup from its start to its end and says whether it is as it was
/// written. Touches no database.
public enum BackupCheck {
    public enum Finding: Sendable, Equatable {
        /// Every byte is as it was written.
        case whole
        /// It can be read to its end, but it has no checksum to compare: a
        /// backup of an earlier version, or a file of another program.
        case notRecorded
        /// It was cut off, or changed since it was written.
        case damaged
    }

    public struct Result: Sendable, Equatable {
        public let finding: Finding
        /// The length of the text, unpacked.
        public let byteCount: Int
    }

    /// Longer than the two lines after the text that the checksum is of.
    private static let endLength = 1024

    /// Holds one chunk at a time and ends with an error when its task is
    /// cancelled. `progress` gets the part that was read, from 0 to 1.
    public static func run(_ url: URL, progress: @Sendable (Double) -> Void = { _ in }) async throws -> Result {
        let file = try ScriptFile(url)
        var hash = SHA256()
        var bytes = 0
        var held = Data()
        var isRecorded = false
        var header: BackupFileHeader?
        var shown = 0.0
        do {
            isRecorded = try BackupFileHeader.recordsChecksum(file)
            header = try BackupFileHeader.read(from: file)
            while case let chunk = try file.read(), !chunk.isEmpty {
                try Task.checkCancellation()
                held.append(chunk)
                if held.count > endLength {
                    let part = held.prefix(held.count - endLength)
                    hash.update(data: part)
                    bytes += part.count
                    held = Data(held.suffix(endLength))
                }
                if file.fractionRead - shown >= 0.01 {
                    shown = file.fractionRead
                    progress(shown)
                }
            }
        } catch BackupFileError.damaged {
            return Result(finding: .damaged, byteCount: bytes)
        }
        let count = bytes + held.count
        switch header {
        case nil, .format1, .unknownFormat: return Result(finding: .notRecorded, byteCount: count)
        case .format2: break
        }
        let last = String(decoding: held, as: UTF8.self).split(whereSeparator: \.isNewline).last
        guard last?.trimmingCharacters(in: .whitespaces) == BackupFileHeader.endLine else {
            return Result(finding: .damaged, byteCount: count)
        }
        guard let seal = held.range(of: Data(BackupFileEnd.checksumStart.utf8), options: .backwards) else {
            return Result(finding: isRecorded ? .damaged : .notRecorded, byteCount: count)
        }
        hash.update(data: held[..<seal.lowerBound])
        bytes += seal.lowerBound
        let isWhole = held[seal.lowerBound...] == BackupFileEnd.seal(hash, bytes: bytes)
        return Result(finding: isWhole ? .whole : .damaged, byteCount: count)
    }

    /// Reads the file at `url` before it is restored when it can say whether
    /// it is whole: a backup with a checksum, and any compressed file.
    /// Throws `BackupFileError.damaged` when it is not. Returns the length of
    /// its text.
    @discardableResult
    public static func beforeRestore(_ url: URL, progress: @Sendable (Double) -> Void = { _ in }) async throws -> Int {
        let file = try ScriptFile(url)
        // The first line can be the damaged one.
        guard try file.isCompressed || BackupFileHeader.recordsChecksum(file) || BackupFileEnd(of: url).contents != nil else {
            return try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        }
        let result = try await run(url, progress: progress)
        guard result.finding != .damaged else { throw BackupFileError.damaged }
        return result.byteCount
    }
}

/// What the start and the end of a `.sql` or `.sql.gz` file say about it.
public struct BackupFileInfo: Sendable, Equatable {
    /// Nil for a file that is not a backup of this app.
    public let header: BackupFileHeader?
    /// Nil where the file does not say, as those of earlier versions.
    public let contents: BackupContents?
    /// Whether the last line is there. Nil where that says nothing: in
    /// format 1, and in a backup that another program compressed.
    public let isComplete: Bool?

    public init?(of url: URL) {
        guard let file = try? ScriptFile(url), let end = try? BackupFileEnd(of: url) else { return nil }
        header = try? BackupFileHeader.read(from: file)
        contents = end.contents
        let canTell = end.isComplete || !file.isCompressed || file.isPackedByApp
        if case .format2 = header, canTell { isComplete = end.isComplete } else { isComplete = nil }
    }
}
