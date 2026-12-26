import Foundation
import Testing

@testable import BerryDriverKit

@Suite("Paced stream")
struct PacedStreamTests {
    private final class Box<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var held: Value
        init(_ value: Value) { held = value }
        var value: Value {
            get { lock.withLock { held } }
            set { lock.withLock { held = newValue } }
        }
    }

    /// The stream of a writer kept by the test.
    private func make(
        limit: Int, onTermination: (@Sendable (Bool) -> Void)? = nil
    ) -> (stream: AsyncThrowingStream<Int, any Error>, writer: PacedWriter<Int>) {
        var kept: PacedWriter<Int>?
        let stream = PacedStream.make(limit: limit) { (writer: PacedWriter<Int>) in
            if let onTermination {
                writer.onTermination { termination in
                    if case .cancelled = termination { onTermination(true) } else { onTermination(false) }
                }
            }
            kept = writer
        }
        return (stream, kept!)
    }

    @Test func everythingWrittenIsReadInOrderPastTheLimit() async throws {
        let (stream, writer) = make(limit: 2)
        for item in 0..<100 { #expect(writer.yield(item)) }
        writer.finish()
        var read: [Int] = []
        for try await item in stream { read.append(item) }
        #expect(read == Array(0..<100))
    }

    @Test func theWriterHasRoomAgainOnceHalfIsTaken() async throws {
        let (stream, writer) = make(limit: 4)
        for item in 0..<3 { writer.yield(item) }
        #expect(writer.hasRoom)
        writer.yield(3)
        #expect(!writer.hasRoom)

        let resumed = Box(0)
        writer.whenRoom { resumed.value += 1 }
        var iterator = stream.makeAsyncIterator()
        _ = try await iterator.next()
        #expect(resumed.value == 0)
        _ = try await iterator.next()
        #expect(resumed.value == 1)
        _ = try await iterator.next()
        #expect(resumed.value == 1)

        writer.whenRoom { resumed.value += 1 }
        #expect(resumed.value == 2)
    }

    @Test func anErrorComesAfterWhatWasWritten() async throws {
        let (stream, writer) = make(limit: 1)
        writer.yield(1)
        writer.yield(2)
        writer.finish(throwing: DriverError.notConnected)
        var read: [Int] = []
        await #expect(throws: DriverError.self) {
            for try await item in stream { read.append(item) }
        }
        #expect(read == [1, 2])
    }

    /// The writer of a finished stream waits for nobody, although its last
    /// items are still unread.
    @Test func anEndedStreamHasRoom() async throws {
        let (stream, writer) = make(limit: 1)
        writer.yield(1)
        #expect(!writer.hasRoom)
        writer.finish()
        #expect(writer.hasRoom)
        await writer.room()
        withExtendedLifetime(stream) {}
    }

    @Test func cancellingTheReaderEndsTheStreamAndReleasesTheWriter() async throws {
        let cancelled = Box<Bool?>(nil)
        let (stream, writer) = make(limit: 1) { cancelled.value = $0 }
        writer.yield(1)
        let taken = Box(false)
        let reader = Task {
            for try await _ in stream { taken.value = true }
        }
        while !taken.value { await Task.yield() }
        reader.cancel()
        try await reader.value

        #expect(cancelled.value == true)
        #expect(!writer.yield(2))
        await writer.room()
    }

    @Test func aCancelledReaderGetsNothingThatWaited() async throws {
        let (stream, writer) = make(limit: 8)
        for item in 0..<100 { writer.yield(item) }
        let read = Task { () -> [Int] in
            var read: [Int] = []
            for try await item in stream {
                read.append(item)
                withUnsafeCurrentTask { $0?.cancel() }
            }
            return read
        }
        #expect(try await read.value == [0])
    }

    @Test func droppingTheStreamEndsIt() async throws {
        let cancelled = Box<Bool?>(nil)
        let writer: PacedWriter<Int>
        do {
            let made = make(limit: 1) { cancelled.value = $0 }
            writer = made.writer
            for item in 0..<3 { writer.yield(item) }
            // Leaves the loop with items unread.
            for try await _ in made.stream { break }
        }
        #expect(cancelled.value == true)
        #expect(!writer.yield(3))
    }

    @Test func whatWasWrittenIsConvertedWhenItIsRead() async throws {
        let converted = Box(0)
        var kept: PacedWriter<Int>?
        let stream = PacedStream.make(
            reading: { (item: Int) -> String in
                converted.value += 1
                return "\(item)"
            }
        ) { kept = $0 }
        let writer = try #require(kept)
        writer.yield(1)
        writer.yield(2)
        #expect(converted.value == 0)
        var iterator = stream.makeAsyncIterator()
        #expect(try await iterator.next() == "1")
        #expect(converted.value == 1)
    }
}
