import BerryCore
import Observation
import SwiftUI

/// What the New Backup sheet knows about the moment its tables will be from.
@MainActor
@Observable
final class BackupReadingModel {
    enum State: Equatable {
        case checking
        case known(BackupReading)
        /// No connection of its own, for this reason.
        case refused(String)
    }

    var state = State.checking
    /// A transaction of the user is open on the connection of the session.
    var hasOpenTransaction = false
    /// The choice to read on the connection of the session after all.
    var usesOpenConnection = false

    /// How the backup reads, or nil while it cannot start.
    var way: BackupService.Way? {
        switch state {
        case .checking: nil
        case .known(let reading): .ownConnection(promised: reading)
        case .refused: usesOpenConnection && !hasOpenTransaction ? .openConnection : nil
        }
    }

    func check(_ session: Session, reading: @Sendable (Session) async throws -> BackupReading = BackupService.reading(of:)) async {
        state = .checking
        do {
            state = .known(try await reading(session))
        } catch is CancellationError {
            return
        } catch {
            state = .refused(Self.message(for: error))
        }
        // Last, since it waits for a statement that runs in the editor.
        hasOpenTransaction = await session.hasOpenTransaction()
    }

    /// Takes in why a backup did not start. False when the error is about
    /// something else.
    func take(_ error: any Error) -> Bool {
        switch error {
        case BackupConnectionError.changed(let reading): state = .known(reading)
        case BackupConnectionError.tableLocked: return false
        case is BackupConnectionError: state = .refused(Self.message(for: error))
        case is OpenTransactionRefusal: hasOpenTransaction = true
        default: return false
        }
        return true
    }

    nonisolated static func message(for error: any Error) -> String {
        switch error {
        case BackupConnectionError.privateDatabase:
            L("The database is in memory or temporary, so only the open connection can read it.")
        case BackupConnectionError.refused(let cause): writeFailureMessage(cause)
        case BackupConnectionError.tableLocked:
            L("Another session has locked a table, as while it changes it. Nothing was written. Try again when it is done.")
        default: writeFailureMessage(error)
        }
    }
}

/// Which moment the tables of a backup are from, in words.
enum BackupReadingText {
    static func headline(isSameMoment: Bool) -> String {
        isSameMoment ? L("All tables from the same moment") : L("Tables are read one after another")
    }

    static func reason(_ reading: BackupReading) -> String {
        switch reading.oneByOne {
        case nil: L("The backup shows the database as it is when it starts, on a connection of its own.")
        case .snapshotIsolationOff:
            L("This database does not allow snapshot isolation, and BerryDB does not change that setting.") + " " + consequence
        case .memoryOptimizedTables:
            L("This database has memory-optimized tables, which SQL Server does not read in a snapshot.") + " " + consequence
        case .shortTransactions:
            L("This server ends a transaction that rests for a few seconds.") + " " + consequence
        case .refused(let answer): L("The server refused a snapshot: \(answer)") + " " + consequence
        case .openConnection: L("The backup reads on the open connection.") + " " + consequence
        }
    }

    static var consequence: String { L("A change made meanwhile can be in one table and missing in another.") }

    /// What else to know before the backup starts.
    static func notes(_ reading: BackupReading) -> [String] {
        var notes: [String] = []
        if !reading.withoutTransactions.isEmpty { notes.append(exceptions(reading.withoutTransactions)) }
        if reading.blocksWriters { notes.append(L("Nothing can write to this file until the backup is done, neither other programs nor the editor.")) }
        if reading.holdsTables {
            notes.append(
                L("Others can read and write meanwhile, but emptying, changing or dropping a table waits until the backup is done.")
                    + " " + L("While such a command waits, everyone who comes to that table after it waits too.")
            )
        }
        if reading.oneByOne == nil, !reading.blocksWriters {
            notes.append(L("Until a long backup is done, the database keeps the old versions of rows that change, which takes room on its disk."))
        }
        return notes
    }

    static func exceptions(_ tables: [String]) -> String {
        let shown = tables.prefix(5).joined(separator: ", ") + (tables.count > 5 ? ", …" : "")
        return L("Except \(tables.count) table(s) whose storage engine has no transactions: \(shown)")
    }

    /// A reader of SQL Server without a snapshot waits for a row that a
    /// transaction has changed.
    static func openTransaction(_ reading: BackupReading) -> String {
        let note = L("A transaction is open in the editor. Its unsaved changes are not in the backup.")
        return switch reading.oneByOne {
        case .snapshotIsolationOff, .memoryOptimizedTables:
            note + " " + L("The backup waits at a table it has changed until you commit or roll back.")
        default: note
        }
    }
}

struct BackupReadingView: View {
    @Bindable var model: BackupReadingModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            switch model.state {
            case .checking:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(L("Checking how the server can be read…")).font(.callout).foregroundStyle(.secondary)
                }
            case .known(let reading):
                headline(isSameMoment: reading.oneByOne == nil)
                caption(BackupReadingText.reason(reading))
                ForEach(BackupReadingText.notes(reading), id: \.self, content: warning)
                if model.hasOpenTransaction { warning(BackupReadingText.openTransaction(reading)) }
            case .refused(let reason):
                Label(L("No connection of its own for the backup"), systemImage: "exclamationmark.triangle").font(.callout.weight(.medium))
                caption(reason)
                Toggle(L("Read one table after another on the open connection"), isOn: $model.usesOpenConnection)
                    .disabled(model.hasOpenTransaction)
                caption(model.hasOpenTransaction
                    ? L("A transaction opened in the editor is still open. Commit or roll back first.") : BackupReadingText.consequence)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func headline(isSameMoment: Bool) -> some View {
        Label(BackupReadingText.headline(isSameMoment: isSameMoment), systemImage: isSameMoment ? "camera.viewfinder" : "list.number")
            .font(.callout.weight(.medium))
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle").font(.caption).fixedSize(horizontal: false, vertical: true)
    }
}
