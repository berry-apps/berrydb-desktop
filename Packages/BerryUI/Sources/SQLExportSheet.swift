import SwiftUI

/// SQL export options: batch size for multi-row INSERTs and whether to
/// prepend the CREATE TABLE DDL.
struct SQLExportSheet: View {
    let source: ExportSource
    let canIncludeDDL: Bool
    let chooseDestination: @MainActor (_ batchSize: Int, _ includeDDL: Bool) -> ExportDestination?

    @State private var batchSize = 100
    @State private var includeDDL = false

    var body: some View {
        ExportSheet(
            title: L("Export SQL"), systemImage: "curlybraces.square", source: source,
            chooseDestination: { chooseDestination(batchSize, includeDDL && canIncludeDDL) }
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
                .disabled(!canIncludeDDL)
                .help(canIncludeDDL ? "" : L("Schema not available"))
        }
    }
}
