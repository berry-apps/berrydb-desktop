import BerryDriverKit
import BerryGraph
import SwiftUI

/// What the screen for findings needs to have a production database checked.
struct ProductionOffer {
    let check: ProductionCheck
    let driver: DriverID
}

/// The words about reading a production database once.
enum ProductionCheckText {
    /// What happens after a click on the button, before anybody clicks it. A
    /// question to the assistant holds what it is about, and its conversations
    /// are stored for every connection.
    static func about(_ driver: DriverID) -> [Line] {
        [
            Line(label: L("What is read"), text: reads(driver)),
            Line(label: L("How it connects"), text: connection(driver)),
            // Without a time: that depends on the server and on the tables. A
            // statement that runs may go on after a stop.
            Line(
                label: L("Load on the database"),
                text: L("Tables and views are read in groups, one after another. The more there are, the longer it takes and the more the database has to do. After “Stop” no further group is read.")
            ),
            Line(
                label: L("What is kept"),
                text: L("What it finds stays in memory until the connection closes. Only answers and conversations with the assistant are saved, on this Mac.")
            ),
        ]
    }

    struct Line: Identifiable {
        let label: String
        let text: String

        var id: String { label }
    }

    private static func reads(_ driver: DriverID) -> String {
        StatsHarvester.reads(driver)
            ? L("The structure of the tables and views and the statistics of the server, one time. No rows.")
            : L("The structure of the tables and views, one time. No rows.")
    }

    /// Where nothing but the statements themselves keeps the database as it
    /// is, they are named.
    private static func connection(_ driver: DriverID) -> String {
        if driver.enforcesReadOnlyMode { return L("It uses a connection of its own, in read-only mode.") }
        return driver == .sqlserver
            ? L("SQL Server has no read-only mode for a connection. BerryDB sends SELECT statements that read the catalog, and statements such as SET that apply only to its own connection.")
            : L("This kind of database has no read-only mode for a connection. BerryDB sends only SELECT statements, and PRAGMA statements that read the structure.")
    }

    static func progress(_ step: SchemaSnapshotReader.Progress?) -> String {
        guard let step else { return L("Listing the tables and views…") }
        return step.done < step.total ? L("Tables and views read: \(step.done) of \(step.total)") : L("Checking…")
    }

    static func checked(at date: Date) -> String {
        L("Checked once on \(date.formatted(date: .abbreviated, time: .shortened)). The result is gone when the connection closes. Answers and conversations with the assistant stay on this Mac.")
    }
}

/// Stands in place of `StoredSchemaFrame` on a production database: what a
/// check would read, its progress, or `content` with what it found.
struct ProductionCheckFrame<Content: View>: View {
    let offer: ProductionOffer
    let schema: StoredSchemaPanel
    /// Nil until there is a report.
    let checkedAt: Date?
    @ViewBuilder let content: Content

    private var check: ProductionCheck { offer.check }

    var body: some View {
        // A list that is there stays, with what is typed in it.
        if check.isReading, !check.hasResult {
            reading
        } else if check.isChoosing, !check.hasResult {
            ProductionSchemaChoice(check: check)
        } else if check.hasResult {
            VStack(spacing: 0) {
                if let failure = check.failure {
                    TabNotice(L("The database could not be checked again. \(failure)"), symbol: "exclamationmark.triangle") { EmptyView() }
                }
                if check.isReading {
                    TabNotice(ProductionCheckText.progress(check.progress), symbol: "lock") { Button(L("Stop")) { check.stop() } }
                } else if check.isChoosing {
                    ProductionSchemaChoice(check: check).frame(maxHeight: 260)
                    Divider()
                } else if let checkedAt {
                    TabNotice(ProductionCheckText.checked(at: checkedAt), symbol: "lock") {
                        Button(L("Check Again")) { check.start() }
                        if schema.status.hasCopy { DeleteCopyButton(panel: schema) }
                    }
                }
                content
            }
        } else {
            explanation
        }
    }

    /// What decides the click stands before it, each point under a word of its
    /// own.
    private var explanation: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.md) {
            Label(schema.status.title, systemImage: schema.status.symbol).font(.headline).accessibilityAddTraits(.isHeader)
            if let failure = check.failure { ProblemLabel(L("The database could not be checked. \(failure)")) }
            Text(L("BerryDB does not check a production database by itself."))
            ForEach(ProductionCheckText.about(offer.driver)) { line in
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: line.label).fontWeight(.medium)
                    Text(verbatim: line.text).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
            if schema.status.hasCopy {
                Text(L("This Mac still has a copy of the schema from before the connection was marked as production. It is not checked."))
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 460, alignment: .leading)
        .padding(.horizontal)
        .scrollsWhereLow {
            VStack(spacing: BerryTheme.Space.sm) {
                Button(L("Check Once")) { check.start() }
                if schema.status.hasCopy { DeleteCopyButton(panel: schema) }
            }
        }
    }

    private var reading: some View {
        let step = check.progress
        return VStack(spacing: BerryTheme.Space.md) {
            Group {
                if let step, step.done < step.total {
                    ProgressView(value: Double(step.done), total: Double(max(step.total, 1)))
                } else {
                    ProgressView()
                }
            }
            .progressViewStyle(.linear)
            .accessibilityLabel(ProductionCheckText.progress(step))
            Text(verbatim: ProductionCheckText.progress(step)).monospacedDigit().foregroundStyle(.secondary).accessibilityHidden(true)
            Button(L("Stop")) { check.stop() }
        }
        .frame(maxWidth: 360)
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Which schemas to read of a database with too many tables for all of them.
private struct ProductionSchemaChoice: View {
    @Bindable var check: ProductionCheck

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Label(L("This database has more than 20,000 tables and views. Choose which schemas to read."), systemImage: "exclamationmark.triangle")
                .fixedSize(horizontal: false, vertical: true)
                .padding()
            Divider()
            List(check.offered) { schema in
                SchemaToggle(name: schema.name, count: schema.count, isOn: isChosen(schema.name))
            }
            Divider()
            HStack {
                Spacer()
                Button(L("Cancel")) { check.stopChoosing() }
                Button(L("Check Once")) { check.start() }.disabled(!check.canStart)
            }
            .padding()
        }
    }

    private func isChosen(_ name: String) -> Binding<Bool> {
        Binding(get: { check.chosen.contains(name) }, set: { if $0 { check.chosen.insert(name) } else { check.chosen.remove(name) } })
    }
}
