import Foundation
import Testing

@testable import BerryCore

/// Security-scoped bookmarks keep access to a file the user chose once the
/// App Sandbox is on:
/// https://developer.apple.com/documentation/security/app_sandbox/accessing_files_from_the_macos_app_sandbox
/// These tests run unsandboxed, where the same calls still create and resolve
/// bookmarks, so they cover the bookkeeping and not the sandbox grant itself.
@Suite("FileBookmark")
struct FileBookmarkTests {
    private func makeTempDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileBookmarkTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeFile(named name: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data("contents".utf8).write(to: url)
        return url
    }

    /// Paths under the temporary directory can differ by a `/private` prefix
    /// depending on how they were produced.
    private func samePath(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.resolvingSymlinksInPath().path == rhs.resolvingSymlinksInPath().path
    }

    @Test func bookmarkRoundTripsToTheSameFile() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try makeFile(named: "a.sqlite", in: directory)

        let data = try FileBookmark.make(for: file)
        let resolved = try FileBookmark.resolve(data)

        #expect(samePath(resolved.url, file))
        #expect(resolved.isStale == false)
        #expect(try Data(contentsOf: resolved.url) == Data("contents".utf8))
    }

    @Test func corruptBookmarkWithAnExistingFileIsRebuiltFromThePath() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try makeFile(named: "intact.sqlite", in: directory)

        guard case let .refreshed(url, _, newBookmark)? = FileBookmark.access(bookmark: Data([0]), path: file.path) else {
            Issue.record("expected .refreshed")
            return
        }
        #expect(samePath(url, file))
        #expect(samePath(try FileBookmark.resolve(newBookmark).url, file))
    }

    @Test func corruptBookmarkWithAMissingFileAsksToChooseAgain() {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("no-such-\(UUID().uuidString).sqlite").path
        guard case let .needsChoosing(lastPath)? = FileBookmark.access(bookmark: Data([0]), path: path) else {
            Issue.record("expected .needsChoosing")
            return
        }
        #expect(lastPath == path)
    }

    @Test func staleBookmarkIsRefreshed() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try makeFile(named: "before.sqlite", in: directory)
        let data = try FileBookmark.make(for: file)
        let renamed = directory.appendingPathComponent("after.sqlite")
        try FileManager.default.moveItem(at: file, to: renamed)

        let outcome = FileBookmark.access(bookmark: data, path: file.path)

        guard case let .refreshed(url, _, newBookmark)? = outcome else {
            Issue.record("expected .refreshed, got \(String(describing: outcome))")
            return
        }
        #expect(samePath(url, renamed))
        #expect(samePath(try FileBookmark.resolve(newBookmark).url, renamed))
    }

    @Test func unresolvableBookmarkAsksToChooseAgain() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try makeFile(named: "gone.sqlite", in: directory)
        let data = try FileBookmark.make(for: file)
        try FileManager.default.removeItem(at: file)

        let outcome = FileBookmark.access(bookmark: data, path: file.path)

        guard case let .needsChoosing(lastPath)? = outcome else {
            Issue.record("expected .needsChoosing, got \(String(describing: outcome))")
            return
        }
        #expect(lastPath == file.path)
    }

    @Test func pathWithoutBookmarkGetsOne() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try makeFile(named: "typed.sqlite", in: directory)

        let outcome = FileBookmark.access(bookmark: nil, path: file.path)

        guard case let .refreshed(url, _, newBookmark)? = outcome else {
            Issue.record("expected .refreshed, got \(String(describing: outcome))")
            return
        }
        #expect(samePath(url, file))
        #expect(samePath(try FileBookmark.resolve(newBookmark).url, file))
    }

    @Test func nothingToOpenReturnsNil() {
        #expect(FileBookmark.access(bookmark: nil, path: nil) == nil)
    }

    @Test func intactBookmarkIsReadyAndKeepsThePath() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try makeFile(named: "kept.sqlite", in: directory)
        let data = try FileBookmark.make(for: file)

        guard case let .ready(url, _)? = FileBookmark.access(bookmark: data, path: file.path) else {
            Issue.record("expected .ready")
            return
        }
        #expect(samePath(url, file))
    }

    @Test func missingFileWithoutBookmarkIsLeftForTheDriverToReport() {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("no-such-\(UUID().uuidString).sqlite").path

        guard case let .ready(url, _)? = FileBookmark.access(bookmark: nil, path: path) else {
            Issue.record("expected .ready")
            return
        }
        #expect(url.path == path)
    }
}
