import Foundation
import Testing

@testable import BerryTunnel

@Suite("SSH tunnel socket directory")
struct SSHTunnelSocketDirectoryTests {
    @Test("The socket directory is private to this user and leaves room in sun_path")
    func privateDirectory() throws {
        let directory = try SSHTunnel.makeSocketDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let attributes = try FileManager.default.attributesOfItem(atPath: directory)
        #expect((attributes[.posixPermissions] as? NSNumber)?.int16Value == 0o700)
        // The sandboxed app's temporary directory is about 70 bytes; the
        // tunnel adds only a short suffix to it.
        let added = SSHTunnel.socketPath(in: directory).utf8.count - NSTemporaryDirectory().utf8.count
        #expect(added <= 16)
    }

    @Test("Each tunnel gets a directory of its own")
    func distinctDirectories() throws {
        let first = try SSHTunnel.makeSocketDirectory()
        let second = try SSHTunnel.makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(atPath: first)
            try? FileManager.default.removeItem(atPath: second)
        }
        #expect(first != second)
    }
}
