import BerryCore
import Foundation
import Testing

@Suite("A file that takes the place of another one")
struct ReplacementFileTests {
    private let target = FileManager.default.temporaryDirectory.appendingPathComponent("replaced-\(UUID().uuidString).txt")

    /// The folder the unfinished file stands in.
    private func folder(of handle: FileHandle) throws -> URL {
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        let result = fcntl(handle.fileDescriptor, F_GETPATH, &path)
        try #require(result == 0)
        return URL(fileURLWithFileSystemRepresentation: path, isDirectory: false, relativeTo: nil).deletingLastPathComponent()
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    @Test(arguments: ["before", nil] as [String?])
    func theTargetChangesOnlyWithTheCommit(before: String?) throws {
        defer { try? FileManager.default.removeItem(at: target) }
        if let before { try Data(before.utf8).write(to: target) }
        let file = try ReplacementFile(for: target)
        defer { file.discard() }
        let place = try folder(of: file.handle)
        try file.handle.write(contentsOf: Data("after".utf8))
        #expect((try? String(contentsOf: target, encoding: .utf8)) == before)

        try file.commit()
        file.discard()
        #expect(try String(contentsOf: target, encoding: .utf8) == "after")
        #expect(!exists(place))
    }

    @Test func aDiscardedFileLeavesNothingBehind() throws {
        defer { try? FileManager.default.removeItem(at: target) }
        try Data("before".utf8).write(to: target)
        let file = try ReplacementFile(for: target)
        let place = try folder(of: file.handle)
        try file.handle.write(contentsOf: Data("half".utf8))
        #expect(exists(place))

        file.discard()
        #expect(!exists(place))
        #expect(try String(contentsOf: target, encoding: .utf8) == "before")
    }
}
