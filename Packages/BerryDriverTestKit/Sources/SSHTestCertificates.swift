import Foundation

/// A certificate authority of one test, with keys that `ssh-keygen` makes for
/// it in a folder of its own.
public final class SSHTestCertificates: Sendable {
    public struct Failure: Error {
        public let output: String
    }

    public let folder: URL
    /// What a server trusts, for `TrustedUserCAKeys`.
    public var authority: String { path("authority.pub") }

    public init() throws {
        // Short and without a space, since an sshd_config names it.
        folder = URL(fileURLWithPath: "/tmp/bca-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try makeKey("authority")
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    public func path(_ name: String) -> String { folder.appendingPathComponent(name).path }

    /// Makes a private key and returns its path. `type` is an argument of
    /// `ssh-keygen -t`, with the size behind a dash.
    @discardableResult
    public func makeKey(_ name: String, type: String = "ed25519", passphrase: String = "") throws -> String {
        let parts = type.split(separator: "-").map(String.init)
        let size = parts.count > 1 ? ["-b", parts[1]] : []
        try Self.keygen(["-q", "-t", parts[0]] + size + ["-N", passphrase, "-C", name, "-f", path(name)])
        return path(name)
    }

    /// Signs the key `name` and returns the path of the certificate, which
    /// replaces an earlier one. `validity` is an argument of `ssh-keygen -V`.
    @discardableResult
    public func sign(
        _ name: String, identity: String = "test", userNames: [String] = [NSUserName()],
        validity: String = "-1h:+1h", isForHosts: Bool = false
    ) throws -> String {
        var arguments = ["-q", "-s", path("authority"), "-I", identity, "-V", validity]
        if !userNames.isEmpty { arguments += ["-n", userNames.joined(separator: ",")] }
        if isForHosts { arguments.append("-h") }
        try Self.keygen(arguments + [path(name + ".pub")])
        return path(name + "-cert.pub")
    }

    private static func keygen(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        // Ends when ssh-keygen does.
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure(output: text) }
    }
}
