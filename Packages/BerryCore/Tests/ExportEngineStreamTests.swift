import BerryDriverKit
import Foundation
import os
import Testing

@testable import BerryCore

/// Exports fed by a running query instead of rows already in memory: a
/// stream can be cancelled, fail half way or change shape, and none of these
/// may leave a file that reads as a complete export.
@Suite("ExportEngine on a live stream")
struct ExportEngineStreamTests {
    private let columns = [ColumnMeta(name: "id", declaredType: "INTEGER")]

    private func temporaryFile() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory() + "berry-export-\(UUID().uuidString).csv")
    }

    private func byteCount(of url: URL) -> Int {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// Iterating a cancelled `AsyncThrowingStream` ends as if the stream had
    /// finished, so without a check of its own the export would return a row
    /// count for a file that stops half way.
    @Test(.timeLimit(.minutes(5)))
    func cancelledExportThrowsAndLeavesNoFile() async throws {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url) }
        // Held for the whole test: a stream whose continuation is gone ends.
        let (stream, continuation) = AsyncThrowingStream<ResultEvent, Error>.makeStream()
        continuation.yield(.columns(columns))
        continuation.yield(.rows([[.int(1)]]))

        let written = OSAllocatedUnfairLock(initialState: 0)
        let export = Task {
            try await ExportEngine.export(stream: stream, to: url, format: .csv()) { rowCount in written.withLock { $0 = rowCount } }
        }
        while written.withLock({ $0 }) == 0 { try await Task.sleep(nanoseconds: 1_000_000) }
        export.cancel()

        await #expect(throws: CancellationError.self) { try await export.value }
        #expect(!exists(url))
        continuation.finish()
    }

    @Test func failureHalfWayRemovesTheUnfinishedFile() async throws {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let stream = AsyncThrowingStream<ResultEvent, Error> { continuation in
            continuation.yield(.columns(columns))
            continuation.yield(.rows([[.int(1)]]))
            continuation.finish(throwing: DriverError.queryFailed(message: "connection reset", code: nil))
        }

        await #expect(throws: DriverError.self) {
            try await ExportEngine.export(stream: stream, to: url, format: .csv())
        }
        #expect(!exists(url))
    }

    /// The save panel lets the user pick a file that already exists, such as
    /// the report of last week. An export that stops half way has nothing
    /// complete to put in its place, so that file stays as it was.
    @Test func anExportThatFailsOrIsCancelledKeepsTheFileItWasToReplace() async throws {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("kept".utf8).write(to: url)
        let failing = AsyncThrowingStream<ResultEvent, Error> { continuation in
            continuation.yield(.columns(columns))
            continuation.yield(.rows([[.int(1)]]))
            continuation.finish(throwing: DriverError.queryFailed(message: "connection reset", code: nil))
        }
        await #expect(throws: DriverError.self) { try await ExportEngine.export(stream: failing, to: url, format: .csv()) }
        #expect(try String(contentsOf: url, encoding: .utf8) == "kept")

        let (stream, continuation) = AsyncThrowingStream<ResultEvent, Error>.makeStream()
        continuation.yield(.columns(columns))
        continuation.yield(.rows([[.int(1)]]))
        let written = OSAllocatedUnfairLock(initialState: 0)
        let export = Task {
            try await ExportEngine.export(stream: stream, to: url, format: .csv()) { rowCount in written.withLock { $0 = rowCount } }
        }
        while written.withLock({ $0 }) == 0 { try await Task.sleep(nanoseconds: 1_000_000) }
        export.cancel()
        await #expect(throws: CancellationError.self) { try await export.value }
        continuation.finish()
        #expect(try String(contentsOf: url, encoding: .utf8) == "kept")

        try await ExportEngine.export(columns: columns, rows: [[.int(7)]], to: url, format: .csv())
        #expect(try String(contentsOf: url, encoding: .utf8) == "id\n7\n")
    }

    /// The save panel lets the user pick a file that already exists. A query
    /// the server refuses has produced nothing to put in its place.
    @Test func queryRefusedBeforeItsFirstRowLeavesTheExistingFile() async throws {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("kept".utf8).write(to: url)
        let stream = AsyncThrowingStream<ResultEvent, Error> { continuation in
            continuation.finish(throwing: DriverError.queryFailed(message: "no such table", code: nil))
        }

        await #expect(throws: DriverError.self) {
            try await ExportEngine.export(stream: stream, to: url, format: .csv())
        }
        #expect(try String(contentsOf: url, encoding: .utf8) == "kept")
    }

    /// A SQL Server batch can hold two reads with no separator between them.
    /// The grid keeps the rows of the last result set, so the file does too,
    /// rather than putting both under the first one's header.
    @Test func laterResultSetReplacesTheEarlierOne() async throws {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let stream = AsyncThrowingStream<ResultEvent, Error> { continuation in
            continuation.yield(.columns(columns))
            continuation.yield(.rows([[.int(1)], [.int(2)]]))
            continuation.yield(.columns([
                ColumnMeta(name: "name", declaredType: "TEXT"), ColumnMeta(name: "city", declaredType: "TEXT"),
            ]))
            continuation.yield(.rows([[.text("An"), .text("Hanoi")]]))
            continuation.finish()
        }

        let count = try await ExportEngine.export(stream: stream, to: url, format: .csv())

        #expect(count == 1)
        #expect(try String(contentsOf: url, encoding: .utf8) == "name,city\nAn,Hanoi\n")
    }

    /// Some drivers repeat the same columns before every batch.
    @Test func repeatedColumnsOfTheSameShapeKeepEveryRow() async throws {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let stream = AsyncThrowingStream<ResultEvent, Error> { continuation in
            for id in 1...3 {
                continuation.yield(.columns(columns))
                continuation.yield(.rows([[.int(Int64(id))]]))
            }
            continuation.finish()
        }

        let count = try await ExportEngine.export(stream: stream, to: url, format: .csv())

        #expect(count == 3)
        #expect(try String(contentsOf: url, encoding: .utf8) == "id\n1\n2\n3\n")
    }
}
