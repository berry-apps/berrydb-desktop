import Darwin
import Foundation

/// The listening Unix socket of the relay, and the file it is bound to.
enum RelaySocket {
    /// `sockaddr_un.sun_path` holds 104 bytes with the terminating NUL
    /// (`char sun_path[104]` in
    /// https://github.com/apple-oss-distributions/xnu/blob/main/bsd/sys/un.h,
    /// and https://developer.apple.com/documentation/kernel/sockaddr_un), so
    /// a path may have at most 103. A longer path is refused rather than cut,
    /// since a cut path names a different file.
    static let maximumPathBytes = 103

    /// The identity of a socket file, so that a server removes the file it
    /// created and not one another server put at the same path.
    struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t

        /// Read with `lstat` on the path: `fstat` on a bound Unix socket
        /// describes the socket, not its file (observed on macOS 27.2:
        /// device -1 and an inode unrelated to the file's).
        init?(path: String) {
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK else { return nil }
            device = info.st_dev
            inode = info.st_ino
        }
    }

    /// A bound and listening socket, and the lock that makes this process the
    /// only server of its path.
    final class Listener: Sendable {
        let descriptor: Int32
        let path: String
        private let file: FileIdentity
        private let lock: Int32

        fileprivate init(descriptor: Int32, path: String, file: FileIdentity, lock: Int32) {
            self.descriptor = descriptor
            self.path = path
            self.file = file
            self.lock = lock
        }

        /// Removes the socket file if it is still the one this listener
        /// created, then gives up the lock. The listening descriptor is
        /// closed by its owner. Call once.
        func release() {
            if FileIdentity(path: path) == file {
                unlink(path)
            }
            close(lock)
        }
    }

    /// Binds and listens at `path`, with the file restricted to its owner.
    ///
    /// Servers first take an exclusive `flock(2)` lock on `<path>.lock` and hold it
    /// for as long as they serve, so two servers starting at once cannot both
    /// decide that the socket file is stale and remove each other's. The lock
    /// file is never removed: removing it would let a third server lock a
    /// new file while the second still holds the old one. A lock that is
    /// held means another live server (`alreadyListening`).
    ///
    /// Under the lock, a file already at `path` is probed with a connection.
    /// When something answers, a server that predates the lock owns it and
    /// it is left alone. When nothing listens (ECONNREFUSED), it is the
    /// leftover of a server that ended without removing it, and it is
    /// replaced. The returned descriptor is non-blocking.
    static func listen(at path: String) throws -> Listener {
        var address = try address(for: path)
        let lock = open(path + ".lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw MCPRelayError.system("open", errno) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(lock)
            throw code == EWOULDBLOCK ? MCPRelayError.alreadyListening : MCPRelayError.system("flock", code)
        }
        do {
            try removeStale(at: path, address: address)
        } catch {
            close(lock)
            throw error
        }

        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            let code = errno
            close(lock)
            throw MCPRelayError.system("socket", code)
        }
        var bound = false
        do {
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            // EADDRINUSE here means a server that predates the lock bound
            // the path after the probe; its file is not this call's to remove.
            guard result == 0 else { throw MCPRelayError.system("bind", errno) }
            bound = true
            // The mode is set before `listen`, and no connection is accepted
            // before `listen`, so there is no moment when another user could
            // connect through a wider mode.
            guard chmod(path, 0o600) == 0 else { throw MCPRelayError.system("chmod", errno) }
            guard Darwin.listen(descriptor, SOMAXCONN) == 0 else { throw MCPRelayError.system("listen", errno) }
            let flags = fcntl(descriptor, F_GETFL)
            guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
                throw MCPRelayError.system("fcntl", errno)
            }
            // Read while the lock is held, so no cooperating server can have
            // replaced the file since `bind`.
            guard let file = FileIdentity(path: path) else { throw MCPRelayError.system("lstat", errno) }
            return Listener(descriptor: descriptor, path: path, file: file, lock: lock)
        } catch {
            close(descriptor)
            if bound { unlink(path) }
            close(lock)
            throw error
        }
    }

    static func address(for path: String) throws -> sockaddr_un {
        let bytes = Array(path.utf8)
        guard bytes.count <= maximumPathBytes else {
            throw MCPRelayError.socketPathTooLong(bytes: bytes.count, limit: maximumPathBytes)
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return address
    }

    private static func removeStale(at path: String, address: sockaddr_un) throws {
        let probe = socket(AF_UNIX, SOCK_STREAM, 0)
        guard probe >= 0 else { throw MCPRelayError.system("socket", errno) }
        defer { close(probe) }
        var address = address
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(probe, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if connected == 0 { throw MCPRelayError.alreadyListening }
        switch errno {
        case ENOENT:
            return
        case ECONNREFUSED:
            guard unlink(path) == 0 || errno == ENOENT else { throw MCPRelayError.system("unlink", errno) }
        case let code:
            throw MCPRelayError.system("connect", code)
        }
    }
}
