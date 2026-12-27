import Darwin
import Foundation
import Synchronization

/// Files written for one run of a client tool, or one sign-in through a C
/// library, and removed after it: root certificates, the connection's password
/// and the settings of a SQL Server login.
///
/// The caller removes a file once the tool that reads it exits. A crash or a
/// forced quit while the tool runs skips that removal, so each new file is
/// preceded by a sweep of the ones earlier runs left behind. A run marks its
/// file as in use with an exclusive flock(2) lock taken when the file is
/// created and held until the file is removed. The kernel drops the lock when
/// the descriptor is closed or the process exits (flock(2)), so an unlocked
/// file belongs to no running import of any app process.
package enum ToolRunFile {
    /// The names one sort of file is written under, and how long a sweep
    /// keeps an unlocked one.
    package struct Kind: Equatable, Sendable {
        let namePrefix: String
        let nameSuffix: String
        /// An unlocked file younger than this survives a sweep. Zero removes
        /// every unlocked file.
        let staleAge: TimeInterval

        package init(namePrefix: String, nameSuffix: String, staleAge: TimeInterval) {
            self.namePrefix = namePrefix
            self.nameSuffix = nameSuffix
            self.staleAge = staleAge
        }
    }

    /// Descriptors that hold the lock of each file this process is using,
    /// keyed by path.
    private static let heldLocks = Mutex<[String: Int32]>([:])

    /// Whether `name` is one `write` gives a file of `kind`: the prefix, an
    /// uppercase UUID as `UUID().uuidString` gives it, and the suffix.
    static func isName(_ name: String, of kind: Kind) -> Bool {
        guard name.hasPrefix(kind.namePrefix), name.hasSuffix(kind.nameSuffix) else { return false }
        let middle = name.dropFirst(kind.namePrefix.count).dropLast(kind.nameSuffix.count)
        guard let uuid = UUID(uuidString: String(middle)) else { return false }
        return uuid.uuidString == middle
    }

    /// Sweeps stale files of `kind` from `directory`, then creates a new
    /// file there holding `contents`, readable by its owner only, and keeps
    /// it locked until `remove(_:)`.
    package static func write(_ contents: Data, kind: Kind, in directory: URL) throws -> URL {
        removeStale(kind: kind, in: directory)
        for _ in 0..<creationAttempts {
            if let url = try writeNew(contents, kind: kind, in: directory) { return url }
        }
        throw POSIXError(.EBUSY, userInfo: [NSFilePathErrorKey: directory.path])
    }

    /// How often `write` tries again after a sweep took the new file away.
    /// One try in seven was lost to a sweep that did nothing but repeat, so
    /// ten in a row are not expected to be.
    private static let creationAttempts = 10

    /// Creates and fills one file; nil when a sweep removed it before it
    /// was locked.
    private static func writeNew(_ contents: Data, kind: Kind, in directory: URL) throws -> URL? {
        let url = directory.appendingPathComponent("\(kind.namePrefix)\(UUID().uuidString)\(kind.nameSuffix)")
        // O_EXCL and O_NOFOLLOW refuse an existing file or symlink at the
        // path.
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_EXLOCK | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO, userInfo: [NSFilePathErrorKey: url.path])
        }
        do {
            // O_EXLOCK creates the file and then locks it, and a sweep can
            // lock and remove the file in between: on macOS 27.3 a thread
            // that swept without pause removed 2992 of 20000 files opened
            // this way. The open then returns once the sweep lets go, and
            // the file has no name left. With the lock held and a name still
            // there, no sweep can remove it any more. Checked before the
            // contents are written.
            var info = stat()
            guard fstat(descriptor, &info) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO, userInfo: [NSFilePathErrorKey: url.path])
            }
            guard info.st_nlink > 0 else {
                close(descriptor)
                return nil
            }
            try write(contents, to: descriptor)
        } catch {
            unlink(url.path)
            close(descriptor)
            throw error
        }
        heldLocks.withLock { $0[url.path] = descriptor }
        return url
    }

    private static func write(_ contents: Data, to descriptor: Int32) throws {
        try contents.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                offset += written
            }
        }
    }

    /// Removes a file a run is done with, then releases its lock. Removing
    /// first means no sweep can find the file unlocked in between.
    package static func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        let descriptor = heldLocks.withLock { $0.removeValue(forKey: url.path) }
        if let descriptor { close(descriptor) }
    }

    /// Removes the files of `kind` in `directory` that runs of this process
    /// still hold, for a process about to exit, which ends those runs
    /// without their own cleanup.
    package static func removeHeld(kind: Kind, in directory: URL) {
        let held = heldLocks.withLock { Array($0.keys) }.map { URL(fileURLWithPath: $0) }
        for url in held where url.deletingLastPathComponent().path == directory.path && isName(url.lastPathComponent, of: kind) {
            remove(url)
        }
    }

    /// Removes files of `kind` in `directory` that no process holds locked
    /// and that are at least `minimumAge` old, `kind.staleAge` when nil.
    /// Only regular files owned by this user, with a name `isName` accepts,
    /// directly inside `directory` are considered; symlinks are never
    /// followed. Errors are ignored: the next sweep tries again.
    package static func removeStale(kind: Kind, in directory: URL, olderThan minimumAge: TimeInterval? = nil, now: Date = Date()) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where isName(name, of: kind) {
            removeIfStale(directory.appendingPathComponent(name).path, olderThan: minimumAge ?? kind.staleAge, now: now)
        }
    }

    private static func removeIfStale(_ path: String, olderThan minimumAge: TimeInterval, now: Date) {
        // O_NOFOLLOW fails on a symlink (open(2)), and O_NONBLOCK keeps an
        // open of a FIFO from waiting for a writer.
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid() else { return }
        if minimumAge > 0 {
            let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
            guard now.timeIntervalSince(modified) >= minimumAge else { return }
        }
        // Fails with EWOULDBLOCK while a running import holds the lock.
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { return }
        // The path is unlinked only if it still names the file that was
        // checked and locked, not one put there since.
        var current = stat()
        guard lstat(path, &current) == 0,
              current.st_dev == info.st_dev,
              current.st_ino == info.st_ino else { return }
        unlink(path)
    }
}
