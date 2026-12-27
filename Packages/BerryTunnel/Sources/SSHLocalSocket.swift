import Darwin

/// Unix domain sockets by path.
enum SSHLocalSocket {
    /// The longest path that fits in an address. Its length field is one byte,
    /// and macOS goes by that and not by the 104 bytes of `sun_path`: bind()
    /// and connect() took 252 bytes on macOS 27.3 and refused 253.
    static let pathLimit = 252

    struct Failure: Error, CustomStringConvertible {
        let code: Int32
        var description: String { String(cString: strerror(code)) }
    }

    /// A connection to the socket at `path`. The caller closes it.
    static func connect(to path: String) throws(Failure) -> Int32 {
        try open(path) { Darwin.connect($0, $1, $2) }
    }

    /// A new socket at `path` that listens. The caller closes it.
    static func listen(at path: String) throws(Failure) -> Int32 {
        try open(path) { descriptor, address, length in
            Darwin.bind(descriptor, address, length) == 0 ? Darwin.listen(descriptor, 128) : -1
        }
    }

    private static func open(
        _ path: String, _ use: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Int32
    ) throws(Failure) -> Int32 {
        let name = Array(path.utf8)
        guard name.count <= pathLimit, !name.contains(0) else { throw Failure(code: ENAMETOOLONG) }
        let address = [UInt8(name.count + 3), UInt8(AF_UNIX)] + name + [0]
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw Failure(code: errno) }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let result = address.withUnsafeBytes { bytes -> Int32 in
            guard let start = bytes.baseAddress else { return -1 }
            return use(descriptor, start.assumingMemoryBound(to: sockaddr.self), socklen_t(bytes.count))
        }
        guard result == 0 else {
            let failure = Failure(code: errno)
            Darwin.close(descriptor)
            throw failure
        }
        return descriptor
    }

    /// The process at the other end of `descriptor`: the one that connected,
    /// or the one that listens, also before it has accepted.
    static func peer(of descriptor: Int32) -> pid_t? {
        var peer: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &peer, &length) == 0 else { return nil }
        return peer
    }

    /// The path of the socket at `path` by the number of its file,
    /// "/.vol/<st_dev>/<st_ino>". A file that takes its place has another
    /// number, so the path then leads nowhere instead of to that file. nil on
    /// a volume without such paths.
    static func numberedPath(of path: String) -> String? {
        guard let file = number(of: path) else { return nil }
        let numbered = "/.vol/\(file.device)/\(file.file)"
        guard let same = number(of: numbered), same == file else { return nil }
        return numbered
    }

    private static func number(of path: String) -> (device: dev_t, file: ino_t)? {
        var status = stat()
        guard lstat(path, &status) == 0, status.st_mode & S_IFMT == S_IFSOCK else { return nil }
        return (status.st_dev, status.st_ino)
    }
}
