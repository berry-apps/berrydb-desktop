import Testing

/// Lets the tests that type in a text field run one after another.
///
/// AppKit moves one view for the text that is typed from window to window. A
/// field that gets the keyboard in one window takes it from the field of
/// another, and the text of that one ends. A person types in one window at a
/// time, but many tests run at once.
struct OneKeyboard: SuiteTrait, TestTrait, TestScoping {
    private actor Turns {
        static let shared = Turns()
        private var isTaken = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func take() async {
            guard isTaken else {
                isTaken = true
                return
            }
            await withCheckedContinuation { waiting.append($0) }
        }

        func pass() {
            guard waiting.isEmpty else { return waiting.removeFirst().resume() }
            isTaken = false
        }
    }

    /// For each test, so that a long suite does not hold up the others.
    var isRecursive: Bool { true }

    func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        guard testCase != nil else { return try await function() }
        await Turns.shared.take()
        do {
            try await function()
        } catch {
            await Turns.shared.pass()
            throw error
        }
        await Turns.shared.pass()
    }
}

extension Trait where Self == OneKeyboard {
    static var oneKeyboard: Self { Self() }
}
