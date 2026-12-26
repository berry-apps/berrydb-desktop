import Darwin
import Foundation
import Testing

@testable import BerryMCPRelay

/// Both ends of a connected Unix socket pair; `peer` plays the helper.
private struct SocketPair {
    let local: Int32
    let peer: Int32

    init() throws {
        var ends: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else { throw POSIXError(.init(rawValue: errno)!) }
        local = ends[0]
        peer = ends[1]
        var on: Int32 = 1
        for end in ends {
            setsockopt(end, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        }
        var timeout = timeval(tv_sec: 120, tv_usec: 0)
        setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    func peerWrite(_ text: String) {
        _ = text.withCString { Darwin.write(peer, $0, strlen($0)) }
    }

    func peerRead(_ count: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        var total = 0
        while total < count {
            let read = bytes.withUnsafeMutableBytes { Darwin.read(peer, $0.baseAddress! + total, count - total) }
            guard read > 0 else { break }
            total += read
        }
        return String(decoding: bytes[..<total], as: UTF8.self)
    }

    func close() {
        Darwin.close(local)
        Darwin.close(peer)
    }
}

@Suite("Relay socket transport", .serialized)
struct RelaySocketTransportTests {
    @Test func linesTravelBothWays() async throws {
        let pair = try SocketPair()
        defer { pair.close() }
        let transport = RelaySocketTransport(descriptor: pair.local)
        try await transport.connect()

        pair.peerWrite("{\"a\":1}\n{\"b\":")
        pair.peerWrite("2}\n")
        var received: [String] = []
        for try await message in await transport.receive() {
            received.append(String(decoding: message, as: UTF8.self))
            if received.count == 2 { break }
        }
        #expect(received == [#"{"a":1}"#, #"{"b":2}"#])

        try await transport.send(Data(#"{"c":3}"#.utf8))
        #expect(pair.peerRead(8) == "{\"c\":3}\n")
        await transport.disconnect()
        await #expect(throws: RelayTransportError.closed) { try await transport.send(Data("x".utf8)) }
    }

    /// The SDK's stdio transport polls its descriptor every 10 ms while
    /// idle; this one must not wake up at all until bytes arrive.
    @Test func idleSessionDoesNotWakeUp() async throws {
        let pair = try SocketPair()
        defer { pair.close() }
        let transport = RelaySocketTransport(descriptor: pair.local)
        try await transport.connect()
        pair.peerWrite("{}\n")
        for try await _ in await transport.receive() { break }
        let afterMessage = transport.readWakeups

        try await Task.sleep(for: .milliseconds(500))
        #expect(transport.readWakeups == afterMessage)
        await transport.disconnect()
    }

    @Test func endOfInputFinishesTheStream() async throws {
        let pair = try SocketPair()
        defer { Darwin.close(pair.local) }
        let transport = RelaySocketTransport(descriptor: pair.local)
        try await transport.connect()
        pair.peerWrite("{}\n")
        Darwin.close(pair.peer)
        var count = 0
        for try await _ in await transport.receive() { count += 1 }
        #expect(count == 1)
        await transport.disconnect()
    }

    @Test func writeQueueBeyondTheBoundEndsTheSession() async throws {
        let pair = try SocketPair()
        defer { pair.close() }
        let transport = RelaySocketTransport(descriptor: pair.local, maximumQueuedBytes: 4096)
        try await transport.connect()

        // The peer never reads: once the socket buffer is full, messages
        // queue until the bound is passed.
        let message = Data(repeating: UInt8(ascii: "x"), count: 1024)
        var refused: Error?
        for _ in 0..<10_000 {
            do {
                try await transport.send(message)
            } catch {
                refused = error
                break
            }
        }
        #expect(refused as? RelayTransportError == .writeQueueFull)
        // The session ends: the receive stream finishes.
        for try await _ in await transport.receive() {}
        await transport.disconnect()
    }

    @Test func lineBeyondTheBoundEndsTheSession() async throws {
        let pair = try SocketPair()
        defer { pair.close() }
        let transport = RelaySocketTransport(descriptor: pair.local, maximumLineBytes: 1024)
        try await transport.connect()
        pair.peerWrite(String(repeating: "y", count: 2048))
        await #expect(throws: RelayTransportError.lineTooLong) {
            for try await _ in await transport.receive() {}
        }
        await transport.disconnect()
    }

    /// A session can end before its transport connected, as when the
    /// server fails to start; the dispatch sources must still be cancelled
    /// and released cleanly.
    @Test func disconnectWithoutConnectReturns() async throws {
        let pair = try SocketPair()
        defer { pair.close() }
        let transport = RelaySocketTransport(descriptor: pair.local)
        await transport.disconnect()
        await #expect(throws: RelayTransportError.closed) { try await transport.send(Data("x".utf8)) }
    }

    /// The written prefix of the buffer must not pile up behind a host
    /// that reads steadily but slower than the app writes, which keeps the
    /// buffer from ever draining.
    @Test func slowSteadyReaderKeepsTheBufferBounded() async throws {
        let pair = try SocketPair()
        defer { pair.close() }
        let bound = 64 * 1024
        let transport = RelaySocketTransport(descriptor: pair.local, maximumQueuedBytes: bound)
        try await transport.connect()

        let reading = Flag()
        reading.set()
        let reader = Thread {
            var chunk = [UInt8](repeating: 0, count: 4096)
            while reading.isSet {
                _ = chunk.withUnsafeMutableBytes { Darwin.read(pair.peer, $0.baseAddress, $0.count) }
                usleep(500)
            }
        }
        reader.start()
        defer { reading.clear() }

        let message = Data(repeating: UInt8(ascii: "z"), count: 1023)
        var largest = 0
        // Four megabytes in total, with the queue kept about half full so
        // it never empties and never passes the bound.
        for _ in 0..<4096 {
            while transport.queuedBytes > bound / 2 {
                try await Task.sleep(for: .milliseconds(1))
            }
            try await transport.send(message)
            largest = max(largest, transport.bufferedBytes)
        }
        #expect(largest <= 2 * bound)
        await transport.disconnect()
    }
}
