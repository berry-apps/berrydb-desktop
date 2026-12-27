import Darwin
import Foundation
import NIOConcurrencyHelpers

/// Whether macOS tells this process which connections belong to a program it
/// started (`SSHPortPeer`). Apple documents neither way of asking, and in the
/// App Sandbox the answer can differ between versions of macOS and signatures
/// of the app, so it is tried out.
enum SSHToolRecognition {
    private static let answer = NIOLockedValueBox<Bool?>(nil)

    /// Tried when the first tool is about to use a tunnel, and kept until the
    /// app ends. Without a result the next tool tries again.
    static func works() async -> Bool {
        if let answer = answer.withLockedValue({ $0 }) { return answer }
        let found = await withCheckedContinuation { (continuation: CheckedContinuation<Bool?, Never>) in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: trial()) }
        }
        if let found { answer.withLockedValue { $0 = found } }
        return found ?? false
    }

    /// Has `program` connect to a port of this process and looks for the
    /// connection among its sockets. nil where it did not connect in time.
    static func trial(
        program: String = "/usr/bin/nc", within limit: Duration = .seconds(5),
        isHeld: (SSHPortPeer, pid_t) -> Bool = { $0.isHeld(by: $1) }
    ) -> Bool? {
        guard let (listener, port) = try? SSHTunnelListener.openPort() else { return nil }
        defer { Darwin.close(listener) }
        // Tells its connection from one that another program made.
        let word = Data(UUID().uuidString.utf8)
        let input = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = ["127.0.0.1", "\(port)"]
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        // Open until the end, or nc could stop before it is looked for.
        defer { try? input.fileHandleForWriting.close() }
        do {
            try input.fileHandleForWriting.write(contentsOf: word)
            try process.run()
        } catch {
            return nil
        }
        defer {
            process.terminate()
            process.waitUntilExit()
        }
        let end = ContinuousClock.now + limit
        while ContinuousClock.now < end {
            var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&waiting, 1, 100) > 0 else { continue }
            var address = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let connection = withUnsafeMutablePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(listener, $0, &length) }
            }
            guard connection >= 0 else { continue }
            defer { Darwin.close(connection) }
            let peer = SSHPortPeer(port: Int(UInt16(bigEndian: address.sin_port)), tunnelPort: port)
            if isHeld(peer, process.processIdentifier) { return true }
            var timeout = timeval(tv_sec: 1, tv_usec: 0)
            setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var said = [UInt8](repeating: 0, count: word.count)
            guard recv(connection, &said, said.count, MSG_WAITALL) == word.count, Data(said) == word else { continue }
            return isHeld(peer, process.processIdentifier)
        }
        return nil
    }
}
