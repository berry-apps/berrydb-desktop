import BerryCore
import BerryDriverKit
import SwiftUI

/// SQL export options: batch size for multi-row INSERTs and whether to
/// prepend the CREATE TABLE DDL.
struct SQLExportSheet: View {
    /// What the catalog says about the table, read before the options show.
    struct Definition: Sendable {
        /// Nil when the engine has no CREATE TABLE or it cannot be read.
        var ddl: String?
        var rules = TableInsertRules()

        /// The comment in front of `ddl`, in which the reader of a definition
        /// says that parts of it are missing.
        var warning: String? {
            guard let ddl, ddl.hasPrefix("-- ") else { return nil }
            return String(ddl.dropFirst(3).prefix { !$0.isNewline })
        }

        /// `zones` are those of the rows that are loaded.
        static func read(of object: SchemaObject, rowsIn zones: Set<String> = [], on session: Session?) async -> Definition {
            guard let session else { return .init() }
            let catalog = SchemaCatalog(session: session)
            var definition = Definition()
            // Without an emitter there is no CREATE TABLE to include.
            if session.config.driver.schemaChangeEmitter != nil, let ddl = try? await createTable(object, on: session, catalog) {
                definition.ddl = ddl.hasSuffix(";") ? ddl : ddl + ";"
            }
            if let rules = try? await catalog.insertRules(for: object.ref, rowsIn: zones) { definition.rules = rules }
            return definition
        }

        /// For a view a table with its columns: most views take no INSERT.
        private static func createTable(_ object: SchemaObject, on session: Session, _ catalog: SchemaCatalog) async throws -> String {
            guard object.kind == .view else { return try await catalog.ddl(of: object) }
            var design = TableDesign(detail: try await catalog.tableDetail(object.ref))
            // As in SHOW CREATE TABLE, which `target` goes by.
            if session.config.driver == .mysql { design.database = nil }
            return try design.statements(driver: session.config.driver, dialect: session.dialect).joined(separator: ";\n")
        }

        /// The table the INSERTs name. SHOW CREATE TABLE names no database,
        /// so a file with it makes the table where it is run, and rows that
        /// name the database would go into the original instead.
        func target(for table: TableRef, driver: DriverID) -> TableRef {
            guard driver == .mysql, ddl != nil else { return table }
            return TableRef(name: table.name)
        }

        /// `source` as it is to be read, and the definition that fits to it
        /// when the table is read again.
        @MainActor
        func forWholeTable(_ source: ExportSource) -> (source: ExportSource, definition: Definition) {
            guard let whole = rules.wholeTable, let table = source.reading(whole.columns) else { return (source, self) }
            var definition = self
            definition.rules.opening = whole.opening
            definition.rules.closing = whole.closing
            if ddl != nil, let createTable = whole.createTable { definition.ddl = createTable + ";" }
            return (table, definition)
        }
    }

    let source: ExportSource
    let load: () async -> Definition
    let chooseDestination: @MainActor (_ batchSize: Int, _ definition: Definition) -> ExportDestination?

    @Environment(\.dismiss) private var dismiss
    @State private var definition: Definition?
    @State private var batchSize = 100
    @State private var includeDDL = false

    var body: some View {
        if let definition {
            sheet(definition)
        } else {
            VStack(spacing: 12) {
                ProgressView()
                Button(L("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(24)
            .task { definition = await load() }
        }
    }

    private func sheet(_ definition: Definition) -> some View {
        let whole = definition.forWholeTable(source)
        return ExportSheet(
            title: L("Export SQL"), systemImage: "curlybraces.square", source: whole.source,
            chooseDestination: { everyRow in
                var chosen = everyRow ? whole.definition : definition
                if !includeDDL { chosen.ddl = nil }
                return chooseDestination(batchSize, chosen)
            }
        ) {
            HStack {
                Text(L("Rows per INSERT"))
                Stepper(value: $batchSize, in: 1...1000, step: 10) {
                    Text(verbatim: "\(batchSize)")
                        .font(.system(.body, design: .monospaced))
                        .frame(width: 50, alignment: .trailing)
                }
            }

            Toggle(L("Include CREATE TABLE"), isOn: $includeDDL)
                .disabled(definition.ddl == nil)
                .help(definition.ddl != nil ? "" : L("Schema not available"))
            if includeDDL, let warning = definition.warning {
                AccessNote(text: warning, symbol: "exclamationmark.triangle", color: .orange)
            }
        }
    }
}
