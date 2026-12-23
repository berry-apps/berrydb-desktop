import Foundation

/// A stream whose writer can wait for its reader. `AsyncThrowingStream`
/// keeps everything written until it is read and does not tell the writer
/// how much that is, so a writer faster than the reader fills the memory.
///
/// Nothing written is ever dropped, and `yield(_:)` never waits: a writer
/// that cannot stop at once, such as one that has just read several batches
/// from a socket, writes them all and then holds off until there is room.
/// Cancelling the reader's task and dropping the stream both end it with
/// `.cancelled`, as they end an `AsyncThrowingStream`. The cancelled
/// reader gets nothing more, where an `AsyncThrowingStream` first hands it
/// everything that waits.
public enum PacedStream {
    /// `limit` is how many written items may wait for the reader before the
    /// writer is asked to hold off.
    public static func make<Element: Sendable>(
        limit: Int = 8, _ build: (PacedWriter<Element>) -> Void
    ) -> AsyncThrowingStream<Element, any Error> {
        make(limit: limit, reading: { $0 }, build)
    }

    /// `reading` turns what was written into what is read. It runs when the
    /// reader takes the item, on the reader's side, which keeps that work
    /// off the thread that writes.
    public static func make<Written: Sendable, Element: Sendable>(
        limit: Int = 8, reading: @escaping @Sendable (Written) -> Element,
        _ build: (PacedWriter<Written>) -> Void
    ) -> AsyncThrowingStream<Element, any Error> {
        let pace = Pace(limit: limit)
        let written = AsyncThrowingStream<Written, any Error> { build(PacedWriter(continuation: $0, pace: pace)) }
        let source = Source(iterator: written.makeAsyncIterator(), pace: pace)
        return AsyncThrowingStream { try await source.next().map(reading) }
    }

    /// The written stream as one reader takes it. A stream has one reader at
    /// a time, so nothing guards the iterator.
    private final class Source<Written: Sendable>: @unchecked Sendable {
        private var iterator: AsyncThrowingStream<Written, any Error>.Iterator
        private let pace: Pace

        init(iterator: AsyncThrowingStream<Written, any Error>.Iterator, pace: Pace) {
            self.iterator = iterator
            self.pace = pace
        }

        func next() async throws -> Written? {
            let item = try await iterator.next()
            if item != nil { pace.took() }
            return item
        }
    }
}

/// The writing end of a `PacedStream`.
public struct PacedWriter<Element: Sendable>: Sendable {
    private let continuation: AsyncThrowingStream<Element, any Error>.Continuation
    private let pace: Pace

    fileprivate init(continuation: AsyncThrowingStream<Element, any Error>.Continuation, pace: Pace) {
        self.continuation = continuation
        self.pace = pace
        onTermination { _ in }
    }

    /// False once the stream has ended and nobody will read the item.
    @discardableResult
    public func yield(_ item: Element) -> Bool {
        pace.wrote()
        if case .terminated = continuation.yield(item) { return false }
        return true
    }

    public func finish(throwing error: (any Error)? = nil) {
        continuation.finish(throwing: error)
    }

    public func onTermination(
        _ handler: @escaping @Sendable (AsyncThrowingStream<Element, any Error>.Continuation.Termination) -> Void
    ) {
        let pace = pace
        continuation.onTermination = { termination in
            pace.end()
            handler(termination)
        }
    }

    /// Whether fewer items than the limit wait for the reader. A stream that
    /// has ended always has room, so that its writer can finish.
    public var hasRoom: Bool { pace.hasRoom }

    /// Calls `resume` once: now when there is room, otherwise when the
    /// reader has taken half of what may wait, or when the stream ends. Half,
    /// so that a writer that is stopped and started does so once in several
    /// items. The call comes from the reader's thread.
    public func whenRoom(_ resume: @escaping @Sendable () -> Void) { pace.whenRoom(resume) }

    /// Returns when `whenRoom(_:)` would call, or when the writer's task is
    /// cancelled, so that a writer passing on another stream can end it.
    public func room() async {
        let wait = Wait()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                wait.start(continuation)
                pace.whenRoom { wait.end() }
            }
        } onCancel: {
            wait.end()
        }
    }
}

/// A wait that several events can end, also before it starts.
private final class Wait: @unchecked Sendable {
    private let lock = NSLock()
    private var ended = false
    private var continuation: CheckedContinuation<Void, Never>?

    func start(_ continuation: CheckedContinuation<Void, Never>) {
        let now = lock.withLock {
            if !ended { self.continuation = continuation }
            return ended
        }
        if now { continuation.resume() }
    }

    func end() {
        let waiting = lock.withLock {
            ended = true
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume()
    }
}

/// How many written items the reader has not taken.
private final class Pace: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var waiting = 0
    private var ended = false
    private var resumes: [@Sendable () -> Void] = []

    init(limit: Int) { self.limit = limit }

    var hasRoom: Bool { lock.withLock { ended || waiting < limit } }

    func wrote() { lock.withLock { waiting += 1 } }

    func took() {
        resume {
            waiting -= 1
            return waiting <= limit / 2
        }
    }

    func end() {
        resume {
            ended = true
            return true
        }
    }

    func whenRoom(_ resume: @escaping @Sendable () -> Void) {
        let now = lock.withLock {
            if ended || waiting < limit { return true }
            resumes.append(resume)
            return false
        }
        if now { resume() }
    }

    /// Calls everyone who waits, outside the lock, when `isTime` says so.
    private func resume(when isTime: () -> Bool) {
        let due: [@Sendable () -> Void] = lock.withLock {
            guard isTime() else { return [] }
            defer { resumes = [] }
            return resumes
        }
        for resume in due { resume() }
    }
}
