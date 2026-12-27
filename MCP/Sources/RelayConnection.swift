import Darwin
import Foundation
import Synchronization

/// Why the helper serves the status tool instead of the app's session.
enum RelayUnavailable: Error, Equatable {
    /// Nothing listens on the app's socket.
    case notRunning
    /// Nothing listens, and the app wrote that no project is enabled.
    case noEnabledProject
    /// The app answered the handshake with `ok: false` and this reason.
    case refused(String)
    /// The app speaks another version of the relay; the text says how the
    /// mismatch showed.
    case versionMismatch(String)
    /// The app closed the connection, or stayed silent, without answering
    /// the handshake. The relay closes a connection whose signature fails
    /// its check without a word.
    case noAnswer
}

/// The helper's side of the app's relay socket: connect, handshake, then
/// copy bytes both ways until either side closes. The app runs the MCP
/// session; nothing here reads the messages it relays.
enum RelayConnection {
    /// The relay protocol version the app's `RelayHandshake` accepts.
    static let version = 1

    /// How long the app may take to answer the handshake. The app opens its
    /// store on the first session, which runs any pending migration.
    static let replyTimeout = 30

    /// The longest answer line the helper reads; the app's are a few dozen
    /// bytes.
    static let maximumReplyBytes = 64 * 1024

    /// A connected socket to `path`, or nil when nothing accepts there.
    /// `sun_path` holds 104 bytes including the terminating NUL
    /// (`<sys/un.h>`), so a longer path can never be listened on.
    static func connect(to path: String) -> Int32? {
        let bytes = Array(path.utf8)
        var address = sockaddr_un()
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        // A write after the app closed its end fails with EPIPE instead of
        // raising SIGPIPE (setsockopt(2), SO_NOSIGPIPE).
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            close(descriptor)
            return nil
        }
        return descriptor
    }

    /// The handshake line: `{"relay":1,"cwd":…,"project":…,"helperVersion":…}`.
    static func handshakeLine(cwd: String, project: String?, helperVersion: String) -> Data {
        let message: [String: Any] = [
            "relay": version, "cwd": cwd, "project": project ?? NSNull(), "helperVersion": helperVersion,
        ]
        var line = (try? JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])) ?? Data()
        line.append(UInt8(ascii: "\n"))
        return line
    }

    /// Sends the handshake and reads the app's answer. On success returns
    /// the bytes that arrived after the answer's newline, which belong to
    /// the session and are relayed first.
    static func handshake(on descriptor: Int32, line: Data) -> Result<Data, RelayUnavailable> {
        guard writeAll(line, to: descriptor) else { return .failure(.noAnswer) }
        var timeout = timeval(tv_sec: replyTimeout, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var received = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while received.firstIndex(of: UInt8(ascii: "\n")) == nil {
            guard received.count < maximumReplyBytes else {
                return .failure(.versionMismatch("its answer could not be read"))
            }
            let count = read(descriptor, &chunk, chunk.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return .failure(.noAnswer) }
            received.append(contentsOf: chunk[0..<count])
        }
        var none = timeval(tv_sec: 0, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &none, socklen_t(MemoryLayout<timeval>.size))
        let newline = received.firstIndex(of: UInt8(ascii: "\n"))!
        let rest = Data(received[(newline + 1)...])
        if let refusal = refusal(in: Data(received[..<newline])) {
            return .failure(refusal)
        }
        return .success(rest)
    }

    /// Nil for the app's acceptance, `{"relay":1,"ok":true}`; otherwise why
    /// the session was not opened. An answer in another relay version, or
    /// one refusing this helper's version, is a version mismatch.
    static func refusal(in answer: Data) -> RelayUnavailable? {
        guard let object = try? JSONSerialization.jsonObject(with: answer) as? [String: Any],
              let relay = object["relay"] as? Int
        else { return .versionMismatch("its answer could not be read") }
        let error = object["error"] as? String
        if relay != version {
            return .versionMismatch(error ?? "it answered in relay version \(relay)")
        }
        if object["ok"] as? Bool == true { return nil }
        guard let error else { return .refused("no reason given") }
        if error.hasPrefix("unsupported relay version") {
            return .versionMismatch(error)
        }
        return .refused(error)
    }

    /// Copies standard input to the socket and the socket to standard output
    /// until the socket ends, then exits. `leftover` is written to standard
    /// output first.
    ///
    /// End of standard input half-closes the socket, so the app sees the end
    /// of the session and closes its side, which ends the copy back. Both
    /// directions block in read(2) on a thread of their own: an idle session
    /// costs no wakeups.
    static func relay(socket descriptor: Int32, leftover: Data, shutdown: HelperShutdown) -> Never {
        let inputClosed = Flag()
        // The host may have left either stream non-blocking; the copy relies
        // on read(2) and write(2) waiting.
        for stream in [STDIN_FILENO, STDOUT_FILENO] {
            let flags = fcntl(stream, F_GETFL)
            if flags >= 0, flags & O_NONBLOCK != 0 {
                _ = fcntl(stream, F_SETFL, flags & ~O_NONBLOCK)
            }
        }
        // A signal shuts both directions down, which ends the copy from the
        // socket and with it the process.
        shutdown.serving { Darwin.shutdown(descriptor, SHUT_RDWR) }
        let input = Thread {
            copy(from: STDIN_FILENO, to: descriptor)
            inputClosed.set()
            Darwin.shutdown(descriptor, SHUT_WR)
        }
        input.start()

        if !leftover.isEmpty, !writeAll(leftover, to: STDOUT_FILENO) {
            exit(0)
        }
        copy(from: descriptor, to: STDOUT_FILENO)
        if !inputClosed.isSet, !shutdown.isRequested {
            HelperBundle.diagnose("BerryDB ended the session.")
        }
        exit(0)
    }

    /// Copies until `source` ends or `destination` refuses a write.
    private static func copy(from source: Int32, to destination: Int32) {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = read(source, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return }
            guard buffer.withUnsafeBytes({ writeAll($0.baseAddress!, count: count, to: destination) }) else { return }
        }
    }

    private static func writeAll(_ data: Data, to descriptor: Int32) -> Bool {
        data.withUnsafeBytes { raw in
            raw.isEmpty || writeAll(raw.baseAddress!, count: raw.count, to: descriptor)
        }
    }

    private static func writeAll(_ bytes: UnsafeRawPointer, count: Int, to descriptor: Int32) -> Bool {
        var offset = 0
        while offset < count {
            let written = write(descriptor, bytes + offset, count - offset)
            if written < 0, errno == EINTR { continue }
            guard written > 0 else { return false }
            offset += written
        }
        return true
    }
}

/// A flag one thread sets and another reads.
final class Flag: Sendable {
    private let value = Mutex(false)

    var isSet: Bool { value.withLock { $0 } }

    func set() { value.withLock { $0 = true } }
}
