import BerryAppGroup
import Darwin
import Foundation

/// A process named by its PID, its start time and its executable, so that
/// a PID the system has since given to another process is never mistaken
/// for it.
struct ProcessIdentity: Hashable, Sendable {
    struct Start: Hashable, Sendable {
        let seconds: UInt64
        let microseconds: UInt64
    }

    let pid: Int32
    let start: Start
    let path: String

    /// The process with this PID now, or nil when there is none or it
    /// cannot be inspected. `proc_pidinfo` and `proc_pidpath` are the
    /// calls `ps` and Activity Monitor use (libproc.h).
    static func of(pid: Int32) -> ProcessIdentity? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = buffer.withUnsafeMutableBytes { proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }
        guard length > 0 else { return nil }
        return ProcessIdentity(
            pid: pid, start: Start(seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec),
            path: String(decoding: buffer.prefix(Int(length)), as: UTF8.self))
    }

    static func current() -> ProcessIdentity? { of(pid: getpid()) }

    var isRunning: Bool { Self.of(pid: pid) == self }
}

/// The processes this app started for tunnels on the system SSH engine,
/// kept in a file so that a later launch can end any the app could not.
///
/// The supervisor ends ssh and ssh-agent when the app exits however it
/// exits. When the supervisor itself is killed with SIGKILL, alone or with
/// the app, the kernel hangs up their process group, which the
/// supervisor's exit orphans (`startSentinel` in the supervisor); that is
/// what ends them in the shipped app. This log is a second line where it
/// can act: in the App Sandbox it cannot, since kill(2) on a process an
/// earlier run started returns EPERM there (observed on macOS 27.3 with a
/// sandboxed, ad-hoc signed probe), so it serves builds run outside the
/// sandbox, such as `swift run`.
///
/// Each process is written here, with the app run that started it, as
/// soon as its PID is known, and removed when its tunnel closes. At
/// launch, every process of a run that is no longer running is ended,
/// provided the PID still names the same process: same start time, same
/// executable.
struct SystemSSHProcessLog: Sendable {
    struct Entry: Equatable, Sendable {
        let owner: ProcessIdentity
        let process: ProcessIdentity
    }

    let fileURL: URL
    /// Serializes the read-modify-write of the file within this process.
    private static let lock = NSLock()

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// `ssh-processes` in `DataDirectory.current()`, beside `known_hosts`.
    static func standard() -> SystemSSHProcessLog {
        let directory = DataDirectory.current()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return SystemSSHProcessLog(fileURL: directory.appendingPathComponent("ssh-processes"))
    }

    func add(_ process: ProcessIdentity, owner: ProcessIdentity) {
        update { $0.append(Entry(owner: owner, process: process)) }
    }

    func remove(_ processes: [ProcessIdentity]) {
        update { entries in entries.removeAll { processes.contains($0.process) } }
    }

    func entries() -> [Entry] {
        Self.lock.withLock { read() }
    }

    /// Ends the recorded processes of every app run that has ended and
    /// forgets all of that run's entries. SIGTERM first, which ssh and
    /// ssh-agent handle by closing their connections and sockets; whatever
    /// is still running after a second is killed. Returns the processes
    /// that were signalled.
    @discardableResult
    func endProcessesOfEndedRuns() -> [ProcessIdentity] {
        var stale: [ProcessIdentity] = []
        update { entries in
            var runningOwners: [ProcessIdentity: Bool] = [:]
            entries.removeAll { entry in
                let ownerRunning = runningOwners[entry.owner] ?? entry.owner.isRunning
                runningOwners[entry.owner] = ownerRunning
                if ownerRunning { return false }
                if entry.process.isRunning { stale.append(entry.process) }
                return true
            }
        }
        for process in stale { kill(process.pid, SIGTERM) }
        for _ in 0..<50 where stale.contains(where: \.isRunning) { usleep(20_000) }
        for process in stale where process.isRunning { kill(process.pid, SIGKILL) }
        return stale
    }

    // MARK: - File format
    //
    // One line per process: the owner's PID and start time, then the
    // process's PID, start time and executable path, separated by tabs. A
    // start time is `seconds.microseconds`. A line that does not parse is
    // dropped on the next write.

    private func update(_ change: (inout [Entry]) -> Void) {
        Self.lock.withLock {
            var entries = read()
            change(&entries)
            let text = entries.map(Self.line).joined()
            try? text.write(to: fileURL, atomically: true, encoding: .utf8)
        }
    }

    private func read() -> [Entry] {
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap(Self.entry)
    }

    private static func line(_ entry: Entry) -> String {
        [String(entry.owner.pid), start(entry.owner.start), entry.owner.path,
         String(entry.process.pid), start(entry.process.start), entry.process.path]
            .joined(separator: "\t") + "\n"
    }

    private static func entry(_ line: Substring) -> Entry? {
        let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
        guard fields.count == 6,
              let ownerPID = Int32(fields[0]), let ownerStart = start(fields[1]), !fields[2].isEmpty,
              let pid = Int32(fields[3]), let processStart = start(fields[4]), !fields[5].isEmpty
        else { return nil }
        return Entry(
            owner: ProcessIdentity(pid: ownerPID, start: ownerStart, path: String(fields[2])),
            process: ProcessIdentity(pid: pid, start: processStart, path: String(fields[5])))
    }

    private static func start(_ start: ProcessIdentity.Start) -> String {
        "\(start.seconds).\(start.microseconds)"
    }

    private static func start(_ text: Substring) -> ProcessIdentity.Start? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, let seconds = UInt64(parts[0]), let microseconds = UInt64(parts[1]) else { return nil }
        return ProcessIdentity.Start(seconds: seconds, microseconds: microseconds)
    }
}
