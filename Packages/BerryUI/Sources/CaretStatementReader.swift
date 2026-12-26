import BerryCore
import BerryDriverKit
import SwiftUI

/// Finds the statement at the caret once the caret rests. It draws nothing,
/// and is a view of its own so that a move of the caret updates only this.
struct CaretStatementReader: View {
    let document: EditorDocument
    let driver: DriverID?
    @State private var reader = EditorTextReader()

    private struct Place: Equatable {
        let caret: Int
        let text: String
        let driver: DriverID?
    }

    var body: some View {
        let place = Place(caret: document.cursorLocation, text: document.text, driver: driver)
        Color.clear.task(id: place) {
            // nanoseconds, not Task.sleep(for:), as in
            // `EditorTabView.schedulePersist`.
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            let range = await reader.statement(at: place.caret, in: place.text, driver: place.driver)
            if !Task.isCancelled { document.statementAtCaret = range }
        }
    }
}

/// Reads the text of an editor away from the main thread, one reading at a
/// time. A reading cannot be stopped, and that of a file of several megabytes
/// takes longer than the pauses in typing, so the next one waits for it. One
/// whose task was cancelled meanwhile is left out.
actor EditorTextReader {
    private var last: (text: String, driver: DriverID?, statements: StatementSplitter.CaretStatements)?

    /// Where the statement at `caret` stands. A text that did not change since
    /// the last call is not read again.
    func statement(at caret: Int, in text: String, driver: DriverID?) -> NSRange? {
        guard !Task.isCancelled else { return nil }
        let statements: StatementSplitter.CaretStatements
        if let last, last.driver == driver, last.text == text {
            statements = last.statements
        } else {
            statements = StatementSplitter.CaretStatements(text, driver: driver)
            last = (text: text, driver: driver, statements: statements)
        }
        return (try? statements.statement(at: caret))?.range
    }

    /// Nil where nothing was read.
    func places(in text: String, driver: DriverID?) -> EditorParameters.Places? {
        guard !Task.isCancelled else { return nil }
        return EditorParameters.places(in: text, driver: driver)
    }
}
