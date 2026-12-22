import Foundation
@testable import BerryCore

/// Stands in for the writer of password files: keeps what it is given and
/// writes nothing, so a test reads the contents without touching the disk.
final class PasswordFileRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [ClientPasswordFile] = []

    /// Where every file is said to have been written.
    let url = URL(fileURLWithPath: "/private/password-files/recorded")

    var files: [ClientPasswordFile] { lock.withLock { recorded } }

    /// The text of each file, in the order written.
    var texts: [String] { files.map { String(decoding: $0.contents, as: UTF8.self) } }

    func write(_ file: ClientPasswordFile) -> URL {
        lock.withLock { recorded.append(file) }
        return url
    }
}
