import Testing

@testable import BerryDriverKit

@Suite("Reading a part again in halves")
struct ReadInHalvesTests {
    private struct Refused: Error { let items: [Int] }
    private struct Lost: Error {}

    private func read(
        _ parts: [[Int]], refused: Set<Int>, atMost: Int = 64, isOver: () -> Bool = { false }
    ) async throws -> (asked: [[Int]], refused: [[Int]], unread: [Int]) {
        var asked: [[Int]] = []
        let left = try await readInHalves(parts, refusalsAtMost: atMost, refusal: { ($0 as? Refused)?.items }, isOver: isOver) { part in
            asked.append(part)
            if part.contains(where: { refused.contains($0) }) { throw Refused(items: part) }
        }
        #expect(left.refused.map(\.items) == left.refused.map(\.refusal), "each part has the refusal of its own")
        return (asked, left.refused.map(\.items), left.unread)
    }

    @Test func theHalvesComeAfterTheOtherParts() async throws {
        let answer = try await read([[1, 2, 3], [4]], refused: [3])
        #expect(answer.asked == [[1, 2, 3], [4], [1], [2, 3], [2], [3]])
        #expect(answer.refused == [[3]] && answer.unread.isEmpty)
    }

    /// The last part is not known to have only bad items.
    @Test func theRefusalsAreCounted() async throws {
        let answer = try await read([[1, 2, 3, 4], [5, 6]], refused: [1, 5], atMost: 2)
        #expect(answer.asked == [[1, 2, 3, 4], [5, 6]])
        #expect(answer.refused == [[5, 6]] && answer.unread == [1, 2, 3, 4])
    }

    @Test func whatIsLeftWhenTheTimeIsOverIsNotAskedFor() async throws {
        var parts = 0
        let answer = try await read([[1], [2], [3]], refused: [], isOver: {
            parts += 1
            return parts > 1
        })
        #expect(answer.asked == [[1]] && answer.unread == [2, 3])
    }

    @Test func anotherErrorEndsTheReading() async {
        await #expect(throws: Lost.self) {
            _ = try await readInHalves([[1, 2]], refusal: { $0 as? Refused }) { _ in throw Lost() }
        }
    }
}
