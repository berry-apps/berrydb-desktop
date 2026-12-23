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
        ExportSheet(
            title: L("Export SQL"), systemImage: "curlybraces.square", source: source,
            chooseDestination: {
                var chosen = definition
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
        }
    }
}
