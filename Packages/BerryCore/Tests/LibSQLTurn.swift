import Testing

/// The suites that write to the libSQL server run one after another. The server
/// has one writer at a time, and one test keeps it for the 5 seconds after
/// which the server refuses the others as well.
struct LibSQLTurn: SuiteTrait, TestScoping {
    private actor Turn {
        private var isTaken = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func take() async {
            if isTaken { await withCheckedContinuation { waiting.append($0) } } else { isTaken = true }
        }

        /// The next one has it at once, so nobody comes between.
        func pass() {
            if waiting.isEmpty { isTaken = false } else { waiting.removeFirst().resume() }
        }
    }

    private static let turn = Turn()

    func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        await Self.turn.take()
        do { try await function() } catch {
            await Self.turn.pass()
            throw error
        }
        await Self.turn.pass()
    }
}

extension SuiteTrait where Self == LibSQLTurn {
    static var oneAtATimeOnLibSQL: Self { LibSQLTurn() }
}
