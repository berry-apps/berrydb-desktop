import BerryDriverKit
import BerryDriverSQLite
import Foundation
import Testing

@testable import BerryCore

/// What a backup says it holds, its check, and compressed files.
@Suite("Contents and check of a backup")
struct BackupContentsTests {
    private static let setup = [
        "CREATE TABLE orders (id INTEGER PRIMARY KEY, note TEXT)",
        "INSERT INTO orders WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 3000) SELECT x, hex(randomblob(20)) FROM c",
    ]

    /// A session on a file with rows, an empty one, and their folder.
    private func with(_ body: (_ source: Session, _ target: Session, _ folder: URL) async throws -> Void) async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("berry-contents-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let manager = ConnectionManager()
        var sessions: [Session] = []
        for name in ["shop.sqlite", "empty.sqlite"] {
            let path = folder.appendingPathComponent(name).path
            FileManager.default.createFile(atPath: path, contents: nil)
            sessions.append(try await manager.open(.sqlite(path: path)))
        }
        for sql in Self.setup { _ = try await BackupRoundTrip.rows(sql, on: sessions[0]) }
        try await body(sessions[0], sessions[1], folder)
        await manager.closeAll()
    }

    private func gzip(_ file: URL) throws -> URL {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        process.arguments = ["-k", file.path]
        try process.run()
        process.waitUntilExit()
        return file.appendingPathExtension("gz")
    }

    @Test(arguments: [false, true])
    func aBackupSaysWhatItHoldsAndIsWhole(isCompressed: Bool) async throws {
        try await with { source, target, folder in
            let file = folder.appendingPathComponent(isCompressed ? "shop.sql.gz" : "shop.sql")
            try await BackupService.backUp(source, options: .init(isCompressed: isCompressed), to: file)
            let info = try #require(BackupFileInfo(of: file))
            #expect(info.contents == BackupContents(database: "shop", hasStructure: true, hasData: true, objects: 1))
            #expect(info.isComplete == true)
            #expect(ScriptFile.isCompressed(file) == isCompressed)
            #expect(try await BackupCheck.run(file).finding == .whole)

            #expect(try await SQLScriptRunner.run(file, on: target, options: .restore(on: target)).isComplete)
            let all = "SELECT * FROM orders ORDER BY id"
            #expect(try await BackupRoundTrip.rows(all, on: target) == BackupRoundTrip.rows(all, on: source))
        }
    }

    @Test(arguments: [false, true])
    func aDamagedOrShortenedBackupIsFoundAndRefused(isCompressed: Bool) async throws {
        try await with { source, target, folder in
            let file = folder.appendingPathComponent("shop.sql"), broken = folder.appendingPathComponent("broken.sql")
            try await BackupService.backUp(source, options: .init(isCompressed: isCompressed), to: file)
            let bytes = try Data(contentsOf: file)
            var damages: [Data] = [Data(bytes.dropLast(1)), Data(bytes.prefix(bytes.count / 2)), Data(bytes.dropLast(bytes.count / 3))]
            for position in [bytes.count / 4, bytes.count / 2, bytes.count - 60] {
                var changed = bytes
                changed[position] ^= 1
                damages.append(changed)
            }
            for (index, damage) in damages.enumerated() {
                try damage.write(to: broken)
                #expect(try await BackupCheck.run(broken).finding == .damaged, "\(index)")
                // The first one has lost no more than its last byte.
                if index == 2 { #expect(BackupFileInfo(of: broken)?.isComplete == false) }
                await #expect(throws: BackupFileError.self, "\(index)") {
                    try await SQLScriptRunner.run(broken, on: target, options: .restore(on: target))
                }
            }
            #expect(try await BackupRoundTrip.rows("SELECT name FROM sqlite_master", on: target).isEmpty)
        }
    }

    /// One written by another program, in one part and in several, also with
    /// the zeros that fill up a block.
    @Test func aFileThatAnotherProgramCompressedIsRestored() async throws {
        try await with { _, target, folder in
            let file = folder.appendingPathComponent("dump.sql")
            try Data("-- MySQL dump 10.13\nCREATE TABLE a (id INTEGER);\nINSERT INTO a VALUES (1);\n".utf8).write(to: file)
            let first = try gzip(file)
            #expect(try DumpInspector.inspect(url: first).format == .gzippedSQL)
            #expect(try DumpInspector.inspect(url: first).detectedDialectName == "MySQL")
            #expect(try await SQLScriptRunner.run(first, on: target, options: .restore(on: target)).succeeded == 2)

            let next = folder.appendingPathComponent("next.sql")
            try Data("INSERT INTO a VALUES (2);\n".utf8).write(to: next)
            let parts = folder.appendingPathComponent("parts.sql.gz")
            let more = try Data(contentsOf: gzip(next))
            try (more + more + Data(count: 700)).write(to: parts)
            #expect(try await BackupCheck.run(parts) == .init(finding: .notRecorded, byteCount: 52))
            #expect(try await SQLScriptRunner.run(parts, on: target, options: .restore(on: target)).succeeded == 2)
            #expect(try await BackupRoundTrip.rows("SELECT count(*) FROM a", on: target) == [[.int(3)]])
        }
    }

    @Test func aBackupThatWasCompressedByHandIsChecked() async throws {
        try await with { source, _, folder in
            let file = folder.appendingPathComponent("shop.sql")
            try await BackupService.backUp(source, to: file)
            let packed = try gzip(file)
            #expect(try !ScriptFile(packed).isPackedByApp)
            #expect(try await BackupCheck.run(packed).finding == .whole)
            // Its end cannot be read without the rest.
            #expect(BackupFileInfo(of: packed)?.isComplete == nil)
            try BackupFileHeader.check(packed, for: .sqlite)
        }
    }

    @Test func aBackupOfAnEarlierVersionIsNotCalledBroken() async throws {
        try await with { _, target, folder in
            let file = folder.appendingPathComponent("old.sql")
            for head in ["-- BerryDB backup; format=2; engine=sqlite; server=3; consistency=none\n", "-- BerryDB backup — shop\n"] {
                try Data((head + "CREATE TABLE IF NOT EXISTS a (id INTEGER);\n-- BerryDB backup complete\n").utf8).write(to: file)
                #expect(try await BackupCheck.run(file).finding == .notRecorded)
                #expect(try #require(BackupFileInfo(of: file)).contents == nil)
                #expect(try await SQLScriptRunner.run(file, on: target, options: .restore(on: target)).isComplete)
            }
        }
    }

    /// The list of backups reads the end of a file only.
    @Test func aLongListOfLeftOutObjectsIsCut() throws {
        let leftOut = (0..<5000).map { SchemaDump.LeftOut(kind: "table", name: "table number \($0)", reason: .needs("other")) }
        let contents = BackupContents(database: "shop", hasStructure: true, hasData: false, objects: 5000, leftOut: leftOut)
        let line = try contents.line()
        #expect(line.utf8.count < 50_000)
        let read = try JSONDecoder().decode(BackupContents.self, from: Data(line.dropFirst(BackupFileEnd.contentsStart.count).utf8))
        #expect(read.leftOutCount == 5000 && read.leftOut.first == leftOut.first && read.leftOut.count > 100)
    }

    @Test func aCheckCanBeStopped() async throws {
        try await with { source, _, folder in
            let file = folder.appendingPathComponent("shop.sql")
            try await BackupService.backUp(source, to: file)
            await #expect(throws: CancellationError.self) {
                try await Task {
                    withUnsafeCurrentTask { $0?.cancel() }
                    return try await BackupCheck.run(file)
                }.value
            }
        }
    }
}
