import Darwin
import Dispatch
import Foundation
import Logging
import MCP
import Synchronization

/// Why a relay connection stopped carrying messages.
enum RelayTransportError: Error, Equatable {
    /// The transport was disconnected, or the connection failed.
    case closed
    /// The host left more than the bound unread; the session ends.
    case writeQueueFull
    /// The host sent more than the bound without a newline; the session ends.
    case lineTooLong
}

/// Newline-delimited MCP messages over one connected socket, without
/// polling.
///
/// The SDK's `StdioTransport` reads a non-blocking descriptor in a loop that
/// sleeps 10 ms whenever nothing is available (`readLoop` in
/// StdioTransport.swift of swift-sdk 0.12.1): about 100 wakeups a second for
/// every idle session, all inside the app. Here a dispatch read source wakes
/// the connection's queue only when bytes or end of input arrive, and a
/// dispatch write source runs only while output is queued and the socket
/// cannot take it yet
/// (https://developer.apple.com/documentation/dispatch/dispatchsource).
///
/// `send` queues the whole message, newline included, before it returns, so
/// messages never interleave. Queued output is bounded: past
/// `maximumQueuedBytes` the connection is shut down and the session ends.
/// One incoming message is bounded by `maximumLineBytes` the same way.
///
/// The descriptor is not closed here. `disconnect()` returns once both
/// dispatch sources are cancelled and their handlers can no longer run, so
/// the owner may close it then.
actor RelaySocketTransport: Transport {
    // Transport requires a nonisolated logger; this one discards everything.
    nonisolated let logger = Logger(label: "berrydb.mcp.relay", factory: { _ in SwiftLogNoOpLogHandler() })

    private let channel: SocketChannel

    init(
        descriptor: Int32, maximumQueuedBytes: Int = 16 * 1024 * 1024, maximumLineBytes: Int = 16 * 1024 * 1024
    ) {
        channel = SocketChannel(
            descriptor: descriptor, maximumQueuedBytes: maximumQueuedBytes, maximumLineBytes: maximumLineBytes
        )
    }

    /// How many times the read handler has run, for tests that check the
    /// connection does not wake while idle.
    nonisolated var readWakeups: Int { channel.readWakeups.load(ordering: .relaxed) }

    /// Bytes held in the write buffer, and those not yet written, for
    /// tests that check the buffer stays bounded.
    nonisolated var bufferedBytes: Int { channel.bufferedBytes.held }
    nonisolated var queuedBytes: Int { channel.bufferedBytes.unwritten }

    func connect() async throws {
        try channel.start()
    }

    func disconnect() async {
        await channel.cancel()
    }

    func send(_ data: Data) async throws {
        try channel.enqueue(data)
    }

    func receive() -> AsyncThrowingStream<Data, Swift.Error> {
        channel.messages
    }
}

/// The I/O state of one connection. Event handlers run on `queue`; the
/// write buffer is shared with `enqueue` callers through `state`.
///
/// `@unchecked Sendable`: the dispatch sources are created once and only
/// activated, suspended, resumed and cancelled, which dispatch allows from
/// any thread; `incoming` is touched only by the read handler on the serial
/// `queue`; everything else is behind `state`.
private final class SocketChannel: @unchecked Sendable {
    private enum WriterState {
        /// Never activated; a dispatch source starts inactive.
        case inactive
        case running
        case suspended
    }

    private struct State {
        var pending = Data()
        var written = 0
        var writer = WriterState.inactive
        var started = false
        /// No further output is accepted: the transport is disconnecting,
        /// the queue overflowed, or a write failed.
        var closed = false
        /// `cancel()` has begun; event handlers do nothing from then on.
        var disconnected = false
    }

    let messages: AsyncThrowingStream<Data, Swift.Error>
    let readWakeups = Atomic<Int>(0)

    private let descriptor: Int32
    private let maximumQueuedBytes: Int
    private let maximumLineBytes: Int
    private let continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
    private let queue = DispatchQueue(label: "dev.berrydb.mcp-relay.connection")
    private let reader: any DispatchSourceRead
    private let writer: any DispatchSourceWrite
    private let cancelled = DispatchGroup()
    private let state = Mutex(State())
    private var incoming = Data()
    /// Leading bytes of `incoming` already searched for a newline, so a
    /// long message is scanned once rather than once per chunk.
    private var scanned = 0

    init(descriptor: Int32, maximumQueuedBytes: Int, maximumLineBytes: Int) {
        self.descriptor = descriptor
        self.maximumQueuedBytes = maximumQueuedBytes
        self.maximumLineBytes = maximumLineBytes
        var continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation!
        messages = AsyncThrowingStream { continuation = $0 }
        self.continuation = continuation
        reader = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        writer = DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: queue)
        for source in [reader as any DispatchSourceProtocol, writer] {
            cancelled.enter()
            source.setCancelHandler { [cancelled] in cancelled.leave() }
        }
        // The handlers retain the channel until the sources are cancelled,
        // which `cancel()` always does.
        reader.setEventHandler { [self] in readAvailable() }
        writer.setEventHandler { [self] in writeAvailable() }
    }

    func start() throws {
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw RelayTransportError.closed
        }
        let first = state.withLock { state in
            defer { state.started = true }
            return !state.started && !state.closed
        }
        if first { reader.activate() }
    }

    /// Bytes held in the write buffer, written prefix included, and those
    /// not yet written.
    var bufferedBytes: (held: Int, unwritten: Int) {
        state.withLock { ($0.pending.count, $0.pending.count - $0.written) }
    }

    func enqueue(_ data: Data) throws {
        enum Outcome { case queued, closed, full }
        let outcome = state.withLock { state -> Outcome in
            guard state.started, !state.closed else { return .closed }
            guard state.pending.count - state.written + data.count + 1 <= maximumQueuedBytes else {
                state.closed = true
                // Shut down under the lock: `cancel()` takes it before it
                // cancels the sources, and the descriptor is closed only
                // after that, so this can never reach a closed descriptor
                // whose number was reused. Shutting down ends input as well,
                // so the read handler finishes the stream and the session
                // ends.
                shutdown(descriptor, SHUT_RDWR)
                return .full
            }
            state.pending.append(data)
            state.pending.append(UInt8(ascii: "\n"))
            switch state.writer {
            case .inactive:
                writer.activate()
            case .suspended:
                writer.resume()
            case .running:
                break
            }
            state.writer = .running
            return .queued
        }
        switch outcome {
        case .queued:
            return
        case .closed:
            throw RelayTransportError.closed
        case .full:
            throw RelayTransportError.writeQueueFull
        }
    }

    /// Cancels both sources and returns once their cancel handlers have run.
    ///
    /// Every source is activated and resumed first. Releasing a suspended
    /// source is a programmer error
    /// (https://developer.apple.com/documentation/dispatch/dispatchobject/suspend()),
    /// releasing an inactive one is undefined (`dispatch_activate` in
    /// <dispatch/object.h>), and neither delivers its cancel handler. The
    /// event handlers check `disconnected` and do nothing then. The descriptor may
    /// be closed once the cancel handlers have run
    /// (https://developer.apple.com/documentation/dispatch/dispatchsourceprotocol/cancel()).
    func cancel() async {
        let activateReader = state.withLock { state in
            state.closed = true
            state.disconnected = true
            switch state.writer {
            case .inactive:
                writer.activate()
            case .suspended:
                writer.resume()
            case .running:
                break
            }
            state.writer = .running
            defer { state.started = true }
            return !state.started
        }
        if activateReader { reader.activate() }
        continuation.finish()
        reader.cancel()
        writer.cancel()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            cancelled.notify(queue: queue) { done.resume() }
        }
    }

    private func readAvailable() {
        readWakeups.add(1, ordering: .relaxed)
        guard !state.withLock({ $0.disconnected }) else { return }
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = chunk.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                incoming.append(contentsOf: chunk[..<count])
                guard deliverLines() else { return }
                continue
            }
            if count < 0, errno == EINTR { continue }
            if count < 0, errno == EAGAIN { return }
            // End of input or a failed read: a source left active at end of
            // input would fire again at once, so it is cancelled.
            continuation.finish()
            reader.cancel()
            return
        }
    }

    /// Yields every complete line; false once the connection is ended
    /// because a line passed the bound.
    private func deliverLines() -> Bool {
        var lineStart = 0
        var index = scanned
        incoming.withUnsafeBytes { bytes in
            while index < bytes.count {
                if bytes[index] == UInt8(ascii: "\n") {
                    if index > lineStart {
                        continuation.yield(Data(bytes[lineStart..<index]))
                    }
                    lineStart = index + 1
                }
                index += 1
            }
        }
        if lineStart > 0 {
            incoming.removeSubrange(incoming.startIndex..<(incoming.startIndex + lineStart))
        }
        scanned = incoming.count
        guard incoming.count > maximumLineBytes else { return true }
        incoming = Data()
        scanned = 0
        continuation.finish(throwing: RelayTransportError.lineTooLong)
        reader.cancel()
        shutdown(descriptor, SHUT_RDWR)
        return false
    }

    private func writeAvailable() {
        state.withLock { state in
            guard !state.disconnected else { return }
            // Output was refused after an overflow or a failed write; a
            // write source left running on a shut-down socket would fire
            // again at once, so it waits suspended for `cancel()`.
            guard !state.closed else {
                writer.suspend()
                state.writer = .suspended
                return
            }
            while state.written < state.pending.count {
                let count = state.pending.withUnsafeBytes { buffer in
                    Darwin.write(descriptor, buffer.baseAddress! + state.written, buffer.count - state.written)
                }
                if count > 0 {
                    state.written += count
                    continue
                }
                if count < 0, errno == EINTR { continue }
                if count < 0, errno == EAGAIN {
                    // A host that reads slowly but steadily may never let
                    // the buffer drain, so the written prefix is dropped
                    // once it is half the buffer. The buffer then stays
                    // below twice the unwritten bytes, which `enqueue`
                    // bounds, and each byte is moved at most once on
                    // average.
                    if state.written * 2 >= state.pending.count {
                        state.pending.removeSubrange(state.pending.startIndex..<(state.pending.startIndex + state.written))
                        state.written = 0
                    }
                    return
                }
                // The host is gone (EPIPE); nothing queued can reach it. The
                // read side sees end of input and ends the session.
                state.closed = true
                break
            }
            state.pending = Data()
            state.written = 0
            writer.suspend()
            state.writer = .suspended
        }
    }
}
