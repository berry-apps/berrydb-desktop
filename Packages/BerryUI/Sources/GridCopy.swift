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
    case html
    case sqlInsert

    var title: String {
        switch self {
        case .csv: String(localized: "Copy as CSV", bundle: berryModuleBundle)
        case .json: String(localized: "Copy as JSON", bundle: berryModuleBundle)
        case .markdown: String(localized: "Copy as Markdown", bundle: berryModuleBundle)
        case .html: String(localized: "Copy as HTML", bundle: berryModuleBundle)
        case .sqlInsert: String(localized: "Copy as SQL INSERT", bundle: berryModuleBundle)
        }
    }
}

@MainActor
enum GridCopy {
    /// Builds the clipboard payload for the picked rows and puts it on the
    /// general pasteboard. HTML goes there twice: as the HTML type, which a
    /// mail or a document shows as a table, and as its source in plain text.
    static func copy(
        format: GridCopyFormat,
        buffer: ResultBuffer,
        rowIndexes: [Int],
        tableRef: TableRef?,
        dialect: (any SQLDialect)?,
        in staging: GridEditStaging? = nil,
        to pasteboard: NSPasteboard = .general
    ) {
        guard let text = text(
            format: format, buffer: buffer, rowIndexes: rowIndexes, tableRef: tableRef, dialect: dialect, in: staging
        ) else { return }
        write(text, formulaProtected: format == .csv, to: pasteboard)
        // The charset is named because the HTML type carries none, and a
        // reader may then take the UTF-8 bytes for another encoding.
        if format == .html { pasteboard.setString("<meta charset=\"utf-8\">" + text, forType: .html) }
    }

    /// Marks clipboard text whose cells this app protected with
    /// `CSVFormulaProtection`. Any other program that writes to the
    /// clipboard clears the whole item, mark included.
    static let formulaProtectedType = NSPasteboard.PasteboardType("com.berrydb.formula-protected-text")

    /// Puts `text` on `pasteboard`, marked when its cells carry the
    /// protection, so a paste into a grid removes exactly what was added.
    static func write(_ text: String, formulaProtected: Bool, to pasteboard: NSPasteboard = .general) {
        pasteboard.copyText(text)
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
    /// (`ClipboardFormatter.csv`). A number of a `Float` column is written
    /// with the digits that tell it from its neighbours, 1.23 and not
    /// 1.2300000190734863.
    static func text(
        format: GridCopyFormat,
        buffer: ResultBuffer,
        rowIndexes: [Int],
        tableRef: TableRef?,
        dialect: (any SQLDialect)?,
        in staging: GridEditStaging? = nil
    ) -> String? {
        var rows = rowIndexes.compactMap { index in
            index < buffer.rowCount ? buffer.rows[index] : nil
        }
        for (column, meta) in buffer.columns.enumerated() where staging?.input(of: meta)?.input.isKeptAsFloat == true {
            for row in rows.indices where column < rows[row].count {
                if case .double(let number) = rows[row][column], let short = Double(Float(number).description) { rows[row][column] = .double(short) }
            }
        }
        guard !rows.isEmpty else { return nil }

        switch format {
        case .csv:
            return ClipboardFormatter.csv(columns: buffer.columns, rows: rows)
        case .json:
            return ClipboardFormatter.json(columns: buffer.columns, rows: rows)
        case .markdown:
            return ClipboardFormatter.markdown(columns: buffer.columns, rows: rows)
        case .html:
            return ClipboardFormatter.html(columns: buffer.columns, rows: rows)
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
    /// Whether the column's type is JSON.
    var isJSON = false
    /// Whether the server stores a JSON document in a form of its own.
    var isJSONStoredAnew = false
    var stamp: GridEditStaging.RowStamp?

    /// Resolves the target from a buffer, honoring an optional overlay value.
    @MainActor
    static func from(
        buffer: ResultBuffer,
        row: Int,
        column: Int,
        overlayValue: BerryValue? = nil,
        in staging: GridEditStaging? = nil
    ) -> CellTarget? {
        guard column < buffer.columns.count else { return nil }
        var value: BerryValue
        if let overlayValue {
            value = overlayValue
        } else if row < buffer.rowCount, column < buffer.rows[row].count {
            value = buffer.rows[row][column]
        } else {
            value = .null
        }
        let meta = buffer.columns[column]
        if case .timestamp = value, let text = value.displayString, let input = staging?.input(of: meta)?.input {
            value = .text(input.edited(text))
        }
        return CellTarget(
            row: row, column: column, value: value, columnName: meta.name,
            isJSON: isJSON(staging?.typeName(of: meta) ?? meta.declaredType),
            isJSONStoredAnew: staging?.input(of: meta)?.isJSONStoredAnew == true, stamp: staging?.stamp(ofRow: row)
        )
    }

    /// Not for `jsonb[]`, whose text is that of an array.
    static func isJSON(_ type: String) -> Bool { ["json", "jsonb"].contains(ReadValueExactness.typeName(type)) }
}

/// Runs when another format is chosen in the save panel.
@MainActor
private final class FormatChoice: NSObject {
    private let apply: () -> Void

    init(_ apply: @escaping () -> Void) { self.apply = apply }

    @objc func changed(_: Any?) { apply() }
}

/// The save panels of the grid exports. Each returns where to write and in
/// which format, or nil when the user cancels; `ExportRun` does the writing.
@MainActor
enum ExportPanel {
    /// CSV, TSV, JSON or an Excel workbook. The file extension follows the
    /// chosen format.
    static func chooseDestination(sheetName: String) -> ExportDestination? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "export.csv"
        panel.allowsOtherFileTypes = true
        panel.allowedContentTypes = [
            UTType.commaSeparatedText,
            UTType.tabSeparatedText,
            UTType.json,
            UTType(filenameExtension: "ndjson"),
            UTType(filenameExtension: "xlsx"),
        ].compactMap(\.self)

        // Accessory: format + encoding + header, so TSV and UTF-16 are reachable
 // instead of inferring everything from the file extension.
        let extensions = ["csv", "tsv", "json", "ndjson", "xlsx"]
        let formatPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        formatPopup.addItems(withTitles: [
            L("CSV (comma)"), L("TSV (tab)"), L("JSON array"), L("NDJSON"), L("Excel workbook (.xlsx)"),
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
        // The encoding, the header row and the protection belong to CSV and
        // TSV: JSON has neither, and a workbook always has the column names
        // and never reads text as a formula.
        let choice = FormatChoice {
            let isText = formatPopup.indexOfSelectedItem < 2
            for control in [encodingPopup, headerCheck, protectionCheck] { control.isEnabled = isText }
            let name = (panel.nameFieldStringValue as NSString).deletingPathExtension
            panel.nameFieldStringValue = "\(name).\(extensions[formatPopup.indexOfSelectedItem])"
        }
        formatPopup.target = choice
        formatPopup.action = #selector(FormatChoice.changed)

        guard withExtendedLifetime(choice, { panel.runModal() }) == .OK, var url = panel.url else { return nil }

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
        case 3: .ndjson
        default: .xlsx(sheetName: sheetName)
        }
        return ExportDestination(url: url, format: format)
    }

 /// SQL export: INSERT statements with a chosen batch size and an
    /// optional CREATE TABLE header, saved via a `.sql` panel.
    static func chooseSQLDestination(
        table: TableRef,
        dialect: any SQLDialect,
        batchSize: Int,
        ddlHeader: String?,
        rules: TableInsertRules
    ) -> ExportDestination? {
        guard let url = chooseFile(named: table.name, fileExtension: "sql") else { return nil }
        return ExportDestination(url: url, format: .sqlInsert(
            table: table, dialect: dialect, batchSize: batchSize, ddlHeader: ddlHeader, rules: rules
        ))
    }

    static func chooseFile(named name: String, fileExtension: String) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: fileExtension)].compactMap(\.self)
        panel.nameFieldStringValue = safeFileName(name, fileExtension: fileExtension)
        return panel.runModal() == .OK ? panel.url : nil
    }
}
