import BerryDriverKit
import BerryGraph
import BerryStore
import SwiftUI

/// The words for where the space is, what has grown and what nothing reads.
enum TableSizesText {
    /// Why there are no sizes at all. Nil where the statistics were not read,
    /// which the top of the screen says.
    static func missing(on engine: SchemaSnapshot.Engine?) -> String? {
        engine == .sqlite ? L("SQLite does not keep the size of a table. Reading it would read the whole file.") : nil
    }

    // MARK: Sizes

    /// In the words of the page of a table, which says of an estimate that it is
    /// one.
    static func size(_ count: Int64, on driver: DriverID) -> String {
        ObjectText.sizeNote(on: driver).isMeasured ? ObjectText.bytes(count) : L("about \(ObjectText.bytes(count))")
    }

    /// Of all tables only when none was left out.
    static func total(_ sizes: TableSizes, in report: FindingsReport, on driver: DriverID) -> String {
        let isWhole = sizes.withoutSize == 0 && report.schemas?.isEmpty != false && report.seesEverything != false
        let sum = size(sizes.total, on: driver)
        return isWhole ? L("All tables: \(sum)") : L("Tables with a known size: \(sum)")
    }

    /// `ObjectText.sizeNote` for more than one table.
    static func note(on driver: DriverID) -> String {
        ObjectText.sizeNote(on: driver).isMeasured ? L("Measured, with their indexes") : L("Estimate, with their indexes")
    }

    /// How the sizes are known.
    static func evidence(readAt: Date?, on engine: SchemaSnapshot.Engine) -> Evidence {
        ObjectText.sizeEvidence(
            isMeasured: ObjectText.sizeNote(on: engine.driver).isMeasured,
            besides: Evidence(count: .estimate, source: .statistics(.notGiven), isKeptForADay: engine == .mysql), readAt: readAt
        )
    }

    /// Nil when the sizes are of the last reading.
    static func earlier(_ sizes: TableSizes) -> String? {
        sizes.readAt.map { L("The last reading gave no sizes. These are from \(AnnotationScreenText.date($0)).") }
    }

    /// Nil when every table has a size.
    static func withoutSize(_ sizes: TableSizes) -> String? {
        switch sizes.withoutSize {
        case 0: nil
        case 1: L("The size of 1 table is not known.")
        default: L("The size of \(sizes.withoutSize) tables is not known.")
        }
    }

    /// Nil where no partition stands by itself.
    static func partitions(_ sizes: TableSizes) -> String? {
        guard sizes.hasPartitionsAlone else { return nil }
        return L("A partitioned table has no size of its own. Its partitions count instead, each by itself.")
    }

    // MARK: Growth

    /// With the day that the size is compared with. Nil where there is none.
    static func growth(
        of row: TableSizes.Row, readAt: Date, on driver: DriverID, now: Date = Date(), locale: Locale = .current
    ) -> String? {
        let last = SchemaStatsDay(day: 0, readAt: readAt, sizeBytes: row.bytes)
        return row.before.flatMap { ObjectText.change(of: last, since: $0, on: driver, now: now, locale: locale)?.words }
    }

    /// Why nothing is said about growth on a production database.
    static var growthNeedsReadings: String {
        L("There is no growth to show. It takes readings a week apart, and BerryDB does not do that by itself on a production database.")
    }

    /// Why the list of what has grown is empty.
    static func noGrowth(_ sizes: TableSizes) -> String {
        guard sizes.isGrowthKnown else { return L("No size from at least a week earlier is known yet.") }
        let share = TableSizes.leastShareOfGrowth.formatted(.percent), size = ObjectText.bytes(TableSizes.leastGrowth)
        return L("No table with readings a week apart grew by \(share) and \(size) or more.")
    }

    /// What the list of what has grown leaves out. Nil when it is nothing, and
    /// when `noGrowth` says it.
    static func withoutEarlierSize(_ sizes: TableSizes) -> String? {
        switch sizes.withoutEarlierSize {
        case _ where !sizes.isGrowthKnown: nil
        case 0: nil
        case 1: L("1 table has no size from a week earlier.")
        default: L("\(sizes.withoutEarlierSize) tables have no size from a week earlier.")
        }
    }

    // MARK: Reads

    static func unread(_ count: Int) -> String {
        L("Tables without a counted read for \(IndexUse.daysToWatch) days or more: \(count)")
    }

    static func lastRead(_ table: TableSizes.Unread) -> String? {
        table.lastReadAt.map { L("Last counted read: \(AnnotationScreenText.date($0))") }
            ?? table.countsSince.map { L("No read counted since \(AnnotationScreenText.date($0))") }
    }

    /// What to know before such a table is taken for one that nobody needs.
    /// PostgreSQL counts what `pg_dump` reads
    /// (https://www.postgresql.org/docs/current/app-pgdump.html).
    static func aboutUnread(on driver: DriverID) -> String {
        let need = L("A job that runs rarely, such as a yearly report, can still need them. If another server has a copy of this database, it counts its own reads.")
        guard driver == .postgres else { return need }
        return need + " " + L("A backup with pg_dump counts as a read, so there can be more tables that nothing else reads.")
    }

    /// Nil when it is known of every table.
    static func unknownReads(_ sizes: TableSizes, on driver: DriverID) -> String? {
        switch sizes.unknownReads {
        case 0: nil
        // It never says so for any table.
        case _ where driver == .mysql: L("This server does not say when a table was last read.")
        case 1: L("For 1 table it is not known whether it was read lately.")
        default: L("For \(sizes.unknownReads) tables it is not known whether they were read lately.")
        }
    }
}

/// The end of the list of findings: where the space is, what has grown, and
/// what nothing reads. It asks nothing and offers no statement.
struct TableSizesSection: View {
    let report: FindingsReport
    @Bindable var model: FindingsModel
    let onReveal: (SchemaObjectKey) -> Void

    private var showsGrown: Bool { model.showsGrown && !report.isOneReading }

    var body: some View {
        if report.sizes != nil || TableSizesText.missing(on: report.engine) != nil { section }
    }

    private var section: some View {
        Section {
            if let sizes = report.sizes, let driver = report.engine?.driver {
                if sizes.largest.isEmpty {
                    Text(L("The last reading gave no sizes.")).fixedSize(horizontal: false, vertical: true).selectionDisabled()
                } else {
                    overview(sizes, driver).selectionDisabled()
                    tables(sizes, driver)
                }
                unread(sizes, driver)
            } else if let missing = TableSizesText.missing(on: report.engine) {
                Text(missing).fixedSize(horizontal: false, vertical: true).selectionDisabled()
            }
        } header: {
            Text(L("Where the space is")).accessibilityAddTraits(.isHeader)
        }
    }

    // MARK: Sizes

    private func overview(_ sizes: TableSizes, _ driver: DriverID) -> some View {
        let total = TableSizesText.total(sizes, in: report, on: driver), note = TableSizesText.note(on: driver)
        return VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            // The button reads out only its question.
            Text(verbatim: total).accessibilityLabel(total + ", " + note)
            if let engine = report.engine {
                EvidenceButton(evidence: TableSizesText.evidence(readAt: sizes.readAt ?? report.statisticsReadAt, on: engine), text: note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let earlier = TableSizesText.earlier(sizes) { AnnotationCaption(earlier) }
            if let missing = TableSizesText.withoutSize(sizes) { AnnotationCaption(missing) }
            if let partitions = TableSizesText.partitions(sizes) { AnnotationCaption(partitions) }
            if report.isOneReading {
                AnnotationCaption(TableSizesText.growthNeedsReadings)
            } else {
                Picker(L("Tables to list"), selection: $model.showsGrown) {
                    Text(L("Largest")).tag(false)
                    Text(L("Grown most")).tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func tables(_ sizes: TableSizes, _ driver: DriverID) -> some View {
        let rows = model.sized(in: report)
        if showsGrown, rows.isEmpty { AnnotationCaption(TableSizesText.noGrowth(sizes)).selectionDisabled() }
        if showsGrown, let missing = TableSizesText.withoutEarlierSize(sizes) { AnnotationCaption(missing).selectionDisabled() }
        ForEach(rows, id: \.rowID) { row in
            TableSizeRow(
                table: row.table, namesSchema: sizes.hasSeveralSchemas, size: TableSizesText.size(row.bytes, on: driver),
                note: showsGrown ? growth(of: row, in: sizes, on: driver) : nil, onReveal: reveal(row.table, by: row.rowID, in: sizes)
            )
        }
    }

    private func growth(of row: TableSizes.Row, in sizes: TableSizes, on driver: DriverID) -> String? {
        (sizes.readAt ?? report.statisticsReadAt).flatMap { TableSizesText.growth(of: row, readAt: $0, on: driver) }
    }

    // MARK: Reads

    @ViewBuilder private func unread(_ sizes: TableSizes, _ driver: DriverID) -> some View {
        if !sizes.unread.isEmpty {
            let heading = FindingsModel.RowID.unreadTables, isOpen = model.isOpen(heading)
            FindingDisclosure(title: TableSizesText.unread(sizes.unread.count), isOpen: isOpen) { model.click(heading) }
                .id(heading)
                .tag(heading)
            if isOpen {
                let shown = model.unread(in: report), rest = FindingsModel.RowID.allUnread
                AnnotationCaption(TableSizesText.aboutUnread(on: driver)).selectionDisabled()
                ForEach(shown, id: \.rowID) { row in
                    TableSizeRow(
                        table: row.table, namesSchema: sizes.hasSeveralSchemas, note: TableSizesText.lastRead(row),
                        onReveal: reveal(row.table, by: row.rowID, in: sizes)
                    )
                }
                if shown.count < sizes.unread.count {
                    Button(L("Show All \(sizes.unread.count)")) { model.click(rest) }.buttonStyle(.link).id(rest).tag(rest)
                }
            }
        }
        if let unknown = TableSizesText.unknownReads(sizes, on: driver) { AnnotationCaption(unknown).selectionDisabled() }
    }

    // MARK: Tables

    private func reveal(_ table: SchemaObjectKey, by row: FindingsModel.RowID, in sizes: TableSizes) -> (() -> Void)? {
        guard !sizes.notInSchema.contains(table) else { return nil }
        return {
            model.selection = row
            onReveal(table)
        }
    }
}

/// One table, which a click opens where the schema lists it.
struct TableSizeRow: View {
    let table: SchemaObjectKey
    /// Where the tables of the list are in more than one schema.
    let namesSchema: Bool
    var size: String?
    var note: String?
    let onReveal: (() -> Void)?

    @Environment(\.backgroundProminence) private var prominence

    private var name: String { namesSchema ? table.qualifiedName : table.name }

    var body: some View {
        if let onReveal {
            Button(action: onReveal) { words.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .help(L("Open Table"))
                .accessibilityLabel([name, size, note].compactMap(\.self).joined(separator: ", "))
                .accessibilityHint(L("Open Table"))
        } else {
            words.accessibilityElement(children: .combine)
        }
    }

    private var words: some View {
        HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.sm) {
            VStack(alignment: .leading, spacing: 1) {
                Text(databaseText: name)
                    // The tint is the colour behind a selected row.
                    .foregroundStyle(onReveal == nil || prominence == .increased ? AnyShapeStyle(.primary) : AnyShapeStyle(.tint))
                    .fixedSize(horizontal: false, vertical: true)
                if let note { AnnotationCaption(note) }
            }
            Spacer(minLength: BerryTheme.Space.sm)
            if let size { Text(verbatim: size).monospacedDigit().foregroundStyle(.secondary).fixedSize() }
        }
    }
}

private extension TableSizes.Row {
    var rowID: FindingsModel.RowID { .sized(table) }
}

private extension TableSizes.Unread {
    var rowID: FindingsModel.RowID { .unread(table) }
}

private extension SchemaSnapshot.Engine {
    /// By which the texts about tables go. libSQL keeps no more than SQLite.
    var driver: DriverID {
        switch self {
        case .postgres: .postgres
        case .mysql, .mariadb: .mysql
        case .sqlserver: .sqlserver
        case .sqlite: .sqlite
        }
    }
}
