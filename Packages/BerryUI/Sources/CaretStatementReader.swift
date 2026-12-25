import BerryCore
import BerryDriverKit
import SwiftUI

/// Finds the statement at the caret once the caret rests. It draws nothing,
/// and is a view of its own so that a move of the caret updates only this.
struct CaretStatementReader: View {
    let document: EditorDocument
    let driver: DriverID?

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
            let reading = Task.detached {
                try? StatementSplitter.statement(at: place.caret, in: place.text, driver: place.driver)?.range
            }
            let range = await reading.value
            if !Task.isCancelled { document.statementAtCaret = range }
        }
    }
}
