import Foundation
import Testing
@testable import BerryDriverKit

@Suite("Stale trust root files are swept from the directory they are written to")
struct TrustRootsFileSweepTests {
    private let directory: URL
    private let fileManager = FileManager.default
    private let contents = Data("not a certificate\n".utf8)
    /// Every file the tests create is made old enough to be swept, so a
    /// survivor is kept for its name, type or lock, not its age.
    private let old = Date(timeIntervalSinceNow: -3 * 24 * 60 * 60)

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TrustRootsFileSweepTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func makeFile(_ name: String, in parent: URL? = nil) throws -> URL {
        let url = (parent ?? directory).appendingPathComponent(name)
        #expect(fileManager.createFile(atPath: url.path, contents: contents))
        try age(url)
        return url
    }

    private func age(_ url: URL) throws {
        try fileManager.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
    }

    private func exists(_ url: URL) -> Bool {
        (try? fileManager.attributesOfItem(atPath: url.path)) != nil
    }

    private func sweep() {
        KeychainTrustRoots.removeStaleFiles(in: directory, olderThan: 24 * 60 * 60)
    }

    @Test("An old file left by an earlier run is removed")
    func removesStaleFile() throws {
        defer { try? fileManager.removeItem(at: directory) }
        let stale = try makeFile("berrydb-trust-roots-\(UUID().uuidString).pem")
        sweep()
        #expect(!exists(stale))
    }

    @Test("Writing a new file first removes the files earlier runs left behind")
    func writingSweeps() throws {
        defer { try? fileManager.removeItem(at: directory) }
        let stale = try makeFile("berrydb-trust-roots-\(UUID().uuidString).pem")
        let new = try KeychainTrustRoots.writeLockedFile(contents, in: directory)
        defer { KeychainTrustRoots.removeFile(new) }
        #expect(!exists(stale))
        #expect(exists(new))
    }

    @Test("A file whose run is still going is kept, and removed once the run releases it")
    func keepsHeldFile() throws {
        defer { try? fileManager.removeItem(at: directory) }
        let held = try KeychainTrustRoots.writeLockedFile(contents, in: directory)
        try age(held)
        sweep()
        #expect(exists(held))
        #expect(try Data(contentsOf: held) == contents)

        KeychainTrustRoots.removeFile(held)
        #expect(!exists(held))
    }

    @Test("A recent unlocked file is kept, since a tool started by a crashed run may still read it")
    func keepsRecentFile() throws {
        defer { try? fileManager.removeItem(at: directory) }
        let recent = directory.appendingPathComponent("berrydb-trust-roots-\(UUID().uuidString).pem")
        #expect(fileManager.createFile(atPath: recent.path, contents: contents))
        sweep()
        #expect(exists(recent))
    }

    @Test("Files whose name only resembles the pattern are kept")
    func keepsOtherNames() throws {
        defer { try? fileManager.removeItem(at: directory) }
        let uuid = UUID().uuidString
        let names = [
            "berrydb-trust-roots-.pem",
            "berrydb-trust-roots-not-a-uuid.pem",
            "berrydb-trust-roots-\(uuid.lowercased()).pem",
            "berrydb-trust-roots-\(uuid).pem.bak",
            "berrydb-trust-roots-\(uuid).PEM",
            "x-berrydb-trust-roots-\(uuid).pem",
            "berrydb-trust-roots-\(uuid)",
            "other.pem",
        ]
        let files = try names.map { try makeFile($0) }
        sweep()
        for file in files {
            #expect(exists(file), "\(file.lastPathComponent) was removed")
        }
    }

    @Test("A symlink with a matching name is not followed, and its target is untouched")
    func doesNotFollowSymlinks() throws {
        defer { try? fileManager.removeItem(at: directory) }
        let target = try makeFile("target.txt")
        let link = directory.appendingPathComponent("berrydb-trust-roots-\(UUID().uuidString).pem")
        try fileManager.createSymbolicLink(at: link, withDestinationURL: target)
        sweep()
        #expect(exists(target))
        #expect(try Data(contentsOf: target) == contents)
        #expect((try? fileManager.destinationOfSymbolicLink(atPath: link.path)) == target.path)
    }

    @Test("A directory with a matching name, and matching files inside a subdirectory, are kept")
    func keepsDirectoriesAndNestedFiles() throws {
        defer { try? fileManager.removeItem(at: directory) }
        let namedDirectory = directory.appendingPathComponent("berrydb-trust-roots-\(UUID().uuidString).pem")
        try fileManager.createDirectory(at: namedDirectory, withIntermediateDirectories: false)
        try age(namedDirectory)
        let subdirectory = directory.appendingPathComponent("nested")
        try fileManager.createDirectory(at: subdirectory, withIntermediateDirectories: false)
        let nested = try makeFile("berrydb-trust-roots-\(UUID().uuidString).pem", in: subdirectory)
        sweep()
        #expect(exists(namedDirectory))
        #expect(exists(nested))
    }

    @Test("A missing directory is not an error")
    func missingDirectory() {
        defer { try? fileManager.removeItem(at: directory) }
        KeychainTrustRoots.removeStaleFiles(
            in: directory.appendingPathComponent("missing"),
            olderThan: 24 * 60 * 60
        )
    }
}
