import BerryDriverKit
import Darwin

/// A file the app writes for ssh, kept open while ssh connects.
///
/// ssh takes no open descriptor for it: it closes all but its standard ones
/// before it reads a file (`ssh -F /dev/fd/9` of OpenSSH 10.6p1: "Bad file
/// descriptor"), and those are in use. It is given the number of the file
/// instead, so a file put in its place is not read.
///
/// A change of the file itself shows. Its mode lets nobody open it for
/// writing, and changing the mode or the name sets the time of its last status
/// change, for which macOS 27.3 takes no other value than the present.
/// Reading does not set it.
final class SSHWrittenFile: Sendable {
    /// The path for ssh.
    let path: String
    private let descriptor: Int32
    private let written: timespec

    /// Writes `text` to a new file at `path`. ssh may add to it where
    /// `isExtendable`; `isUnchanged` then says nothing. `name` is what ssh is
    /// given on a volume that does not lead to files by number.
    init(_ text: String, at path: String, isExtendable: Bool = false, name: String? = nil) throws {
        let descriptor = try SystemSSHFiles.create(path, with: text, mode: isExtendable ? 0o600 : 0o400)
        self.descriptor = descriptor
        let status = Self.status(of: descriptor)
        written = status.st_ctimespec
        let numbered = "/.vol/\(status.st_dev)/\(status.st_ino)"
        let same = open(numbered, O_RDONLY | O_CLOEXEC)
        defer { if same >= 0 { close(same) } }
        self.path = same >= 0 && Self.status(of: same).st_ino == status.st_ino ? numbered : name ?? path
    }

    deinit { close(descriptor) }

    /// Whether nobody has changed, moved or removed the file.
    var isUnchanged: Bool {
        let now = Self.status(of: descriptor).st_ctimespec
        return now.tv_sec == written.tv_sec && now.tv_nsec == written.tv_nsec
    }

    static let changed = DriverError.connectionFailed(
        "SSH: another program changed the settings that BerryDB wrote for ssh, so the tunnel was closed before "
            + "anything was sent to the database. Connect again")

    private static func status(of descriptor: Int32) -> stat {
        var status = stat()
        fstat(descriptor, &status)
        return status
    }
}
