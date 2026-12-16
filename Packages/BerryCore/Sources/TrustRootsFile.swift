import Darwin
import Foundation
import Synchronization

/// Lifetime of the PEM files `writePEMFile(in:)` writes.
///
/// The caller removes a file once the tool that reads it exits. A crash or a
/// forced quit while the tool runs skips that removal, so each new file is
/// preceded by a sweep of the ones earlier runs left behind. A run marks its
/// file as in use with an exclusive flock(2) lock taken when the file is
/// created and held until the file is removed. The kernel drops the lock when
/// the descriptor is closed or the process exits (flock(2)), so an unlocked
/// file belongs to no running import of any app process.
extension KeychainTrustRoots {
    static let fileNamePrefix = "berrydb-trust-roots-"
    static let fileNameSuffix = ".pem"

    /// An unlocked file younger than this is kept. A child started with
    /// Foundation's Process keeps running after its parent is killed
    /// (verified on macOS 27.2: `/bin/sleep` started with Process was
    /// reparented to launchd after `kill -9` of the parent), so psql or
    /// pg_restore started by a run that crashed can outlive the lock and
    /// still open the file when it reconnects.
    static let staleFileAge: TimeInterval = 24 * 60 * 60

    /// Descriptors that hold the lock of each file this process is using,
    /// keyed by path.
    private static let heldLocks = Mutex<[String: Int32]>([:])

    /// Whether `name` is one this type writes: the prefix, an uppercase
    /// UUID as `UUID().uuidString` gives it, and the suffix.
    static func isTrustRootsFileName(_ name: String) -> Bool {
        guard name.hasPrefix(fileNamePrefix), name.hasSuffix(fileNameSuffix) else { return false }
        let middle = name.dropFirst(fileNamePrefix.count).dropLast(fileNameSuffix.count)
        guard let uuid = UUID(uuidString: String(middle)) else { return false }
        return uuid.uuidString == middle
    }

    /// Sweeps stale files from `directory`, then creates a new file there
    /// holding `contents`, readable by its owner only, and keeps it locked
    /// until `removeFile(_:)`.
    static func writeLockedFile(_ contents: Data, in directory: URL) throws -> URL {
        removeStaleFiles(in: directory, olderThan: staleFileAge)
        let url = directory.appendingPathComponent("\(fileNamePrefix)\(UUID().uuidString)\(fileNameSuffix)")
        // O_EXLOCK takes the lock as part of the open (open(2)), so a sweep
        // in another process never sees the new file unlocked. O_EXCL and
        // O_NOFOLLOW refuse an existing file or symlink at the path.
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_EXLOCK | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO, userInfo: [NSFilePathErrorKey: url.path])
        }
        do {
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
    public static func removeFile(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        let descriptor = heldLocks.withLock { $0.removeValue(forKey: url.path) }
        if let descriptor { close(descriptor) }
    }

    /// Removes files this type wrote in `directory` that no process holds
    /// locked and that are older than `minimumAge`. Only regular files
    /// owned by this user, with a name `isTrustRootsFileName` accepts,
    /// directly inside `directory` are considered; symlinks are never
    /// followed. Errors are ignored: a leftover file costs disk space only,
    /// as it holds public root certificates.
    static func removeStaleFiles(in directory: URL, olderThan minimumAge: TimeInterval, now: Date = Date()) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where isTrustRootsFileName(name) {
            removeIfStale(directory.appendingPathComponent(name).path, olderThan: minimumAge, now: now)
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
        let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
        guard now.timeIntervalSince(modified) >= minimumAge else { return }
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
