import Darwin

/// Starts a program with `posix_spawn`, which, unlike `Foundation.Process`,
/// can start it in a session of its own and close every descriptor the
/// caller did not name.
public enum Spawn {
    /// Where a child's standard stream comes from.
    public enum Stream: Sendable {
        /// The caller's own descriptor of the same number.
        case inherit
        case devNull
        /// A descriptor of the caller, duplicated onto the stream.
        case descriptor(Int32)
    }

    public struct Failure: Error, CustomStringConvertible, Sendable {
        public let program: String
        public let code: Int32
        public var description: String { "cannot start \(program): \(String(cString: strerror(code)))" }
    }

    /// Starts `path` with `arguments` (the program name first) and exactly
    /// `environment`, and returns its process ID.
    ///
    /// `POSIX_SPAWN_CLOEXEC_DEFAULT` closes every descriptor other than the
    /// three standard streams in the child, so no pipe end of the caller
    /// outlives the caller in a child, where it would keep the other end
    /// from ever seeing end of file. `newSession` adds
    /// `POSIX_SPAWN_SETSID`, so the child and everything it starts leave
    /// the caller's session and process group, and a signal sent to the
    /// caller's group from a terminal does not reach them; the caller ends
    /// them itself. `directory`, when given, is the child's working
    /// folder, which the programs it starts inherit. `processGroup`, when
    /// given, is the process group the child joins, 0 for a new group of
    /// its own. `descriptors` become the child's descriptors 3, 4 and on,
    /// in order.
    public static func start(
        _ path: String, arguments: [String], environment: [String: String],
        stdin: Stream, stdout: Stream, stderr: Stream, newSession: Bool, directory: String? = nil,
        processGroup: pid_t? = nil, descriptors: [Int32] = []
    ) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        // posix_spawn_file_actions_addchdir, its replacement, needs macOS 26.
        if let directory { posix_spawn_file_actions_addchdir_np(&actions, directory) }
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }

        for (number, stream) in [(Int32(0), stdin), (1, stdout), (2, stderr)] {
            switch stream {
            case .inherit:
                posix_spawn_file_actions_addinherit_np(&actions, number)
            case .devNull:
                posix_spawn_file_actions_addopen(&actions, number, "/dev/null", number == 0 ? O_RDONLY : O_WRONLY, 0)
            case .descriptor(let descriptor):
                posix_spawn_file_actions_adddup2(&actions, descriptor, number)
            }
        }
        // A descriptor of the caller may already have the number another
        // is to get in the child, so each goes first to a number above all
        // of them and the targets, then to its target. File actions run in
        // order, and the temporary copies are closed, since
        // `POSIX_SPAWN_CLOEXEC_DEFAULT` keeps whatever a file action opened.
        let firstTemporary = max(descriptors.max() ?? 0, Int32(2 + descriptors.count)) + 1
        for (index, descriptor) in descriptors.enumerated() {
            posix_spawn_file_actions_adddup2(&actions, descriptor, firstTemporary + Int32(index))
        }
        for index in descriptors.indices {
            posix_spawn_file_actions_adddup2(&actions, firstTemporary + Int32(index), 3 + Int32(index))
            posix_spawn_file_actions_addclose(&actions, firstTemporary + Int32(index))
        }
        // Signals the caller ignores would stay ignored across exec
        // (execve(2)), so the child gets every signal back at its default
        // action and with none blocked.
        var flags = Int32(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)
        if newSession { flags |= Int32(POSIX_SPAWN_SETSID) }
        if let processGroup {
            flags |= Int32(POSIX_SPAWN_SETPGROUP)
            posix_spawnattr_setpgroup(&attributes, processGroup)
        }
        posix_spawnattr_setflags(&attributes, Int16(flags))
        var defaults = sigset_t()
        sigfillset(&defaults)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var empty = sigset_t()
        sigemptyset(&empty)
        posix_spawnattr_setsigmask(&attributes, &empty)

        let argv = arguments.map { strdup($0) } + [nil]
        let envp = environment.sorted { $0.key < $1.key }.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for pointer in argv { free(pointer) }
            for pointer in envp { free(pointer) }
        }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, path, &actions, &attributes, argv, envp)
        guard result == 0 else { throw Failure(program: path, code: result) }
        return pid
    }

    /// A pipe whose two ends close on exec, so neither leaks into a child
    /// started by any other code of the process; `start` duplicates the end
    /// a child needs onto its standard stream, which clears the flag there.
    public static func pipe() throws -> (read: Int32, write: Int32) {
        var ends: [Int32] = [-1, -1]
        guard Darwin.pipe(&ends) == 0 else { throw Failure(program: "pipe", code: errno) }
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        return (ends[0], ends[1])
    }
}
