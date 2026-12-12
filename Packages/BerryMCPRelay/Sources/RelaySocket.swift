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

    /// The identity of the socket file a server created, so that `stop()`
    /// removes that file and not one another server put at the same path.
    struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t

        init?(path: String) {
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK else { return nil }
            device = info.st_dev
            inode = info.st_ino
        }
    }

    /// Binds and listens at `path`, with the file restricted to its owner.
    ///
    /// A file already at `path` is probed with a connection first. When
    /// something answers, another live server owns it, and it is left alone.
    /// When nothing listens (ECONNREFUSED), it is the leftover of a server
    /// that ended without removing it, and it is replaced. The returned
    /// descriptor is non-blocking.
    static func listen(at path: String) throws -> (descriptor: Int32, file: FileIdentity) {
        var address = try address(for: path)
        try removeStale(at: path, address: address)

        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw MCPRelayError.system("socket", errno) }
        var bound = false
        do {
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            // EADDRINUSE here means another server bound the path after the
            // probe; its file is not this call's to remove.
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
            guard let file = FileIdentity(path: path) else { throw MCPRelayError.system("lstat", errno) }
            return (descriptor, file)
        } catch {
            close(descriptor)
            if bound { unlink(path) }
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
