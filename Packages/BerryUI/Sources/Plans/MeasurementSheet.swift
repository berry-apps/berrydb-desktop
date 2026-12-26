import BerryCore
import SwiftUI

/// Shown before a statement is run to be measured: the statement, and what
/// the rollback after it does not undo.
struct MeasurementSheet: View {
    let measurement: StatementMeasurement
    let session: Session
    let onStart: (Duration) -> Void
    @Environment(\.dismiss) private var dismiss
    /// Bound as text: a field with a number keeps what is typed to itself until
    /// it loses the focus, which a click on a button does not take.
    @State private var typed = String(StatementMeasurement.defaultLimit.components.seconds)

    private static let longest = 3_600

    /// The time limit that `typed` says. Nil when it is none.
    static func limit(_ typed: String) -> Int? {
        Int(typed.trimmingCharacters(in: .whitespaces)).flatMap { (1...longest).contains($0) ? $0 : nil }
    }

    private var seconds: Binding<Int> { Binding { Self.limit(typed) ?? 1 } set: { typed = String($0) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
                HStack(spacing: BerryTheme.Space.sm) {
                    Text(L("Run and Measure")).font(.headline)
                    if session.isProduction { ProductionBadge().accessibilityLabel(L("PRODUCTION")) }
                }
                Text(verbatim: AlertWritePrompter.location(of: WriteTarget(session: session)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(BerryTheme.Space.md)
            Divider()
            PlanDocumentView(text: measurement.statement, label: L("Statement"))
                .frame(minHeight: 60, maxHeight: .infinity)
            Divider()
            VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
                ForEach(Self.notes(on: measurement), id: \.self) { note in
                    Text(verbatim: note).fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.callout)
            .padding(BerryTheme.Space.md)
            Divider()
            footer
        }
        .connectionWaitBanner(session)
        .frame(width: 560, height: measurement.isWrite ? 460 : 320)
    }

    private var footer: some View {
        HStack(spacing: BerryTheme.Space.sm) {
            Text(L("Time limit in seconds:"))
            TextField(L("Time limit in seconds:"), text: $typed)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .frame(width: 64)
            Stepper(L("Time limit in seconds:"), value: seconds, in: 1...Self.longest, step: 10).labelsHidden()
            Spacer()
            Button(L("Cancel"), role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            Button(L("Run and Measure")) {
                guard let limit = Self.limit(typed) else { return }
                dismiss()
                onStart(.seconds(limit))
            }
            .keyboardShortcut(.defaultAction)
            .disabled(Self.limit(typed) == nil)
        }
        .padding(BerryTheme.Space.md)
    }

    static func notes(on measurement: StatementMeasurement, bundle: Bundle = berryModuleBundle) -> [String] {
        func text(_ key: String.LocalizationValue) -> String { String(localized: key, bundle: bundle) }
        var notes: [String] = []
        if measurement.isWrite {
            notes = [
                text("The statement really runs, on a connection of its own. Then its changes are rolled back."),
                text("The rollback does not undo used sequence and identity values, changes to tables without transactions, or what a trigger or function does outside the database."),
                text("The rows it changes stay locked until it ends, so others may have to wait."),
            ]
        } else {
            notes = [text("The statement really runs, on a connection of its own. Its rows are not shown.")]
        }
        if measurement.leavesOutTheChange {
            notes.append(text("MySQL measures how the rows are found. The time to change them, and an error in doing so, are not reported."))
        }
        if measurement.unseen.contains(.openTransaction) {
            notes.append(text("The changes of your open transaction are not seen. If they lock the same rows, the statement waits until the time limit."))
        }
        if measurement.unseen.contains(.sessionState) {
            notes.append(text("Temporary tables and settings of your session are not there."))
        }
        return notes
    }
}
