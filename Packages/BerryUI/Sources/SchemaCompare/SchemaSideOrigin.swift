import BerryGraph
import Foundation

/// Where the schema of one side is from.
enum SchemaSideOrigin: Equatable, Sendable {
    /// The server, read when the comparison runs.
    case now
    /// The recorded history of the connection.
    case recorded(at: Date)
    /// A named point of the connection.
    case point(SchemaPoint)
    case file(copy: SchemaSideFile)

    var date: Date? {
        if case let .recorded(date) = self { return date }
        return nil
    }

    var point: SchemaPoint? {
        if case let .point(point) = self { return point }
        return nil
    }

    var file: SchemaSideFile? {
        if case let .file(file) = self { return file }
        return nil
    }
}

/// A schema file as it was when it was opened, since the file itself can
/// change or go.
struct SchemaSideFile: Equatable, Sendable {
    let name: String
    let data: Data
    let snapshot: SchemaSnapshot

    init(name: String, data: Data) throws {
        self.name = name
        self.data = data
        snapshot = try SchemaFile.snapshot(from: data)
    }

    static func == (one: Self, other: Self) -> Bool { one.name == other.name && one.data == other.data }

    /// Reads and checks it away from the main actor.
    static func open(_ url: URL) async throws -> SchemaSideFile {
        try await Task.detached {
            try SchemaSideFile(name: url.lastPathComponent, data: read(url))
        }.value
    }

    /// Reads no further than a schema file can go, whatever its size is said
    /// to be. A file that another app writes meanwhile is read again, so that
    /// a half of it is not called damaged.
    ///
    /// `NSFileCoordinator` would wait for that app. On macOS 27.2 a call of it
    /// can wait for ever once the files beside a SQLite database were
    /// registered in the same process (`SQLiteRelatedItems`).
    private static func read(_ url: URL) throws -> Data {
        var data = Data()
        for _ in 0..<3 {
            let before = state(of: url)
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            data = try handle.read(upToCount: SchemaFile.largest + 1) ?? Data()
            if state(of: url) == before { break }
        }
        return data
    }

    private static func state(of url: URL) -> [String] {
        let known = try? FileManager.default.attributesOfItem(atPath: url.path)
        let written = (known?[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate
        return [String(describing: known?[.size] as? Int), String(describing: written), String(describing: known?[.systemFileNumber] as? Int)]
    }
}
