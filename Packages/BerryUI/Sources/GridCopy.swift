import AppKit
import BerryCore
import BerryDriverKit
import Foundation
import UniformTypeIdentifiers

/// Copy-as formats surfaced in the grid context menu.
enum GridCopyFormat: CaseIterable {
    case csv
    case json
    case markdown
    case sqlInsert

    var title: String {
        switch self {
        case .csv: String(localized: "Copy as CSV", bundle: berryModuleBundle)
        case .json: String(localized: "Copy as JSON", bundle: berryModuleBundle)
        case .markdown: String(localized: "Copy as Markdown", bundle: berryModuleBundle)
        case .sqlInsert: String(localized: "Copy as SQL INSERT", bundle: berryModuleBundle)
        }
    }
}

@MainActor
enum GridCopy {
    /// Builds the clipboard payload for the picked rows and puts it on the
    /// general pasteboard.
    static func copy(
        format: GridCopyFormat,
        buffer: ResultBuffer,
        rowIndexes: [Int],
        tableRef: TableRef?,
        dialect: (any SQLDialect)?
    ) {
        guard let text = text(
            format: format, buffer: buffer, rowIndexes: rowIndexes, tableRef: tableRef, dialect: dialect
        ) else { return }
        write(text, formulaProtected: format == .csv)
    }

    /// Marks clipboard text whose cells this app protected with
    /// `CSVFormulaProtection`. Any other program that writes to the
    /// clipboard clears the whole item, mark included.
    static let formulaProtectedType = NSPasteboard.PasteboardType("com.berrydb.formula-protected-text")

    /// Puts `text` on `pasteboard`, marked when its cells carry the
    /// protection, so a paste into a grid removes exactly what was added.
    static func write(_ text: String, formulaProtected: Bool, to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        if formulaProtected { pasteboard.setData(Data(), forType: formulaProtectedType) }
    }

    /// The clipboard text for a paste into a grid, and whether this app
    /// protected it. Text from anywhere else is pasted with every apostrophe
    /// it has: `'+84…` copied from another program is data, not protection.
    static func pasteText(from pasteboard: NSPasteboard = .general) -> (text: String, formulaProtected: Bool)? {
        guard let text = pasteboard.string(forType: .string) else { return nil }
        return (text, pasteboard.types?.contains(formulaProtectedType) == true)
    }

    /// The clipboard payload for the picked rows, or nil when there is
    /// nothing to copy. CSV is protected against spreadsheet formulas
    /// (`ClipboardFormatter.csv`).
    static func text(
        format: GridCopyFormat,
        buffer: ResultBuffer,
        rowIndexes: [Int],
        tableRef: TableRef?,
        dialect: (any SQLDialect)?
    ) -> String? {
        let rows = rowIndexes.compactMap { index in
            index < buffer.rowCount ? buffer.rows[index] : nil
        }
        guard !rows.isEmpty else { return nil }

        switch format {
        case .csv:
            return ClipboardFormatter.csv(columns: buffer.columns, rows: rows)
        case .json:
            return ClipboardFormatter.json(columns: buffer.columns, rows: rows)
        case .markdown:
            return ClipboardFormatter.markdown(columns: buffer.columns, rows: rows)
        case .sqlInsert:
            guard let tableRef, let dialect else { return nil }
            return ClipboardFormatter.sqlInserts(
                table: tableRef, columns: buffer.columns, rows: rows, dialect: dialect
            )
        }
    }
}

/// Target of the cell viewer sheet.
struct CellTarget: Identifiable {
    let id = UUID()
    let row: Int
    let column: Int
    let value: BerryValue
    let columnName: String

    /// Resolves the target from a buffer, honoring an optional overlay value.
    @MainActor
    static func from(
        buffer: ResultBuffer,
        row: Int,
        column: Int,
        overlayValue: BerryValue? = nil
    ) -> CellTarget? {
        guard column < buffer.columns.count else { return nil }
        let value: BerryValue
        if let overlayValue {
            value = overlayValue
        } else if row < buffer.rowCount, column < buffer.rows[row].count {
            value = buffer.rows[row][column]
        } else {
            value = .null
        }
        return CellTarget(
            row: row, column: column,
            value: value, columnName: buffer.columns[column].name
        )
    }
}

/// Shared export flow: save panel → streaming ExportEngine over
/// the buffer's rows; format follows the chosen file extension.
@MainActor
enum ExportPanel {
    static func present(buffer: ResultBuffer) async -> String? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "export.csv"
        panel.allowsOtherFileTypes = true
        panel.allowedContentTypes = [
            UTType.commaSeparatedText,
            UTType.tabSeparatedText,
            UTType.json,
            UTType(filenameExtension: "ndjson"),
        ].compactMap(\.self)

        // Accessory: format + encoding + header, so TSV and UTF-16 are reachable
 // instead of inferring everything from the file extension.
        let extensions = ["csv", "tsv", "json", "ndjson"]
        let formatPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        formatPopup.addItems(withTitles: [
            L("CSV (comma)"), L("TSV (tab)"), L("JSON array"), L("NDJSON"),
        ])
        let encodingPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        encodingPopup.addItems(withTitles: ["UTF-8", "UTF-16"])
        let headerCheck = NSButton(checkboxWithTitle: L("Include header row"), target: nil, action: nil)
        headerCheck.state = .on
        // On by default: an exported file is most often opened in a
        // spreadsheet, where a text cell starting with `=`, `+`, `-` or `@`
        // would run as a formula. Off writes every value exactly as stored,
        // for a file another program reads.
        let protectionCheck = NSButton(
            checkboxWithTitle: L("Protect when opened in a spreadsheet"), target: nil, action: nil
        )
        protectionCheck.state = .on
        protectionCheck.toolTip = L("CSV and TSV: text starting with =, +, - or @ gets a leading apostrophe so a spreadsheet shows it as text instead of running it as a formula.")

        let stack = NSStackView(views: [
            NSTextField(labelWithString: L("Format:")), formatPopup,
            NSTextField(labelWithString: L("Encoding:")), encodingPopup,
            headerCheck, protectionCheck,
        ])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.alignment = .centerY
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 16, bottom: 8, right: 16)
        stack.frame = NSRect(x: 0, y: 0, width: 820, height: 40)
        panel.accessoryView = stack

        guard panel.runModal() == .OK, var url = panel.url else { return nil }

        let index = formatPopup.indexOfSelectedItem
        let ext = extensions[index]
        if url.pathExtension.lowercased() != ext {
            url = url.deletingPathExtension().appendingPathExtension(ext)
        }
        let encoding: String.Encoding = encodingPopup.indexOfSelectedItem == 1 ? .utf16 : .utf8
        let header = headerCheck.state == .on
        let protection = protectionCheck.state == .on
        let format: ExportFormat = switch index {
        case 0: .csv(delimiter: ",", header: header, encoding: encoding, formulaProtection: protection)
        case 1: .csv(delimiter: "\t", header: header, encoding: encoding, formulaProtection: protection)
        case 2: .jsonArray
        default: .ndjson
        }
        do {
            let count = try await ExportEngine.export(
                columns: buffer.columns,
                rows: buffer.rows,
                to: url,
                format: format
            )
            return String(localized: "Exported \(count) rows", bundle: berryModuleBundle)
        } catch {
            return error.localizedDescription
        }
    }

 /// SQL export: INSERT statements with a chosen batch size and an
    /// optional CREATE TABLE header, saved via a `.sql` panel.
    static func presentSQL(
        buffer: ResultBuffer,
        table: TableRef,
        dialect: any SQLDialect,
        batchSize: Int,
        ddlHeader: String?
    ) async -> String? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "sql")].compactMap(\.self)
        // The table name comes from the server; the suggestion carries no
        // separator, whatever the panel would make of one.
        panel.nameFieldStringValue = "\(safeFileComponent(table.name)).sql"
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do {
            let count = try await ExportEngine.export(
                columns: buffer.columns,
                rows: buffer.rows,
                to: url,
                format: .sqlInsert(
                    table: table, dialect: dialect,
                    batchSize: batchSize, ddlHeader: ddlHeader
                )
            )
            return String(localized: "Exported \(count) rows", bundle: berryModuleBundle)
        } catch {
            return error.localizedDescription
        }
    }
}
