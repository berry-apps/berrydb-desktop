import BerryCore
import BerryDriverKit
import Foundation
import Observation

/// How an import ended, for the tab.
public struct ImportOutcome: Equatable, Sendable {
    public enum Kind: Sendable {
        case done
        case failed
        /// The person said no, or stopped it.
        case cancelled
    }

    public let text: String
    public let kind: Kind
    /// A table that the import made and could not take away again.
    public var leftTable: SchemaObject?
}

/// What is known about the table that rows are imported into.
struct ImportTarget: Sendable {
    var columns: [ColumnInfo] = []
    /// The columns that no two of its rows share, nil when the server does
    /// not say.
    var keys: [UniqueKey]?
    /// Whether an import that fails leaves the table as it was, nil when that
    /// could not be read.
    var undoesRows: Bool?
}

/// An import as the tab sets it up and runs it: the file, read again when its
/// delimiter or encoding is chosen, the table columns its columns go into, and
/// what is said about both before anything is written. The workspace keeps it,
/// since a view goes away when another tab comes to the front.
@MainActor
@Observable
final class ImportCSVModel {
    let driver: DriverID?
    /// What the database holds now.
    private let objects: () -> [SchemaObject]
    /// Reads the character set that a new table has unless it names one.
    private let characterSet: @MainActor () async -> String?

    init(
        driver: DriverID?, objects: @escaping () -> [SchemaObject] = { [] },
        characterSet: @escaping @MainActor () async -> String? = { nil }
    ) {
        self.driver = driver
        self.objects = objects
        self.characterSet = characterSet
    }

    private(set) var url: URL?
    /// The last file that could be read. While `isReading`, still the one
    /// before it.
    private(set) var file: CSVFile?
    private(set) var failure: Failure?
    private(set) var isReading = false
    private(set) var delimiter: Character = CSVFile.delimiters[0]
    private(set) var encoding = CSVFile.Encoding.utf8
    /// Whether the first row holds the names of the columns. Until the person
    /// chooses, it does when one of them is that of a table column.
    var hasHeader: Bool {
        get { chosenHeader ?? isHeaderFound }
        set {
            chosenHeader = newValue
            matchColumns()
        }
    }
    private var chosenHeader: Bool?
    private var isHeaderFound = true
    /// The apostrophes an export put in front of formula characters are left
    /// out, so that an exported table is imported as it was. Nothing in the
    /// file says who wrote them, so the tab offers it whenever there are such
    /// values and shows the result in the preview. Until the person chooses,
    /// it is on for a file that looks like an export.
    var removesFormulaProtection: Bool {
        get { chosenRemoval ?? file?.isFormulaProtected ?? false }
        set {
            chosenRemoval = newValue
            readTypes()
        }
    }
    /// Kept when the same file is read again with another delimiter or
    /// encoding, as `chosenMarker` is.
    private var chosenRemoval: Bool?

    /// A field with this text is NULL. Empty for none.
    var nullMarker: String {
        get { chosenMarker ?? (file?.holdsNullMarker == true ? CSVFile.usualNullMarker : "") }
        set {
            chosenMarker = newValue
            // Not after each letter.
            readTypes(after: .milliseconds(300))
        }
    }
    private var chosenMarker: String?
    /// Nil for the one that fits the engine.
    var batchSize: Int?

    /// The reading in progress or the last one, for tests to wait for.
    @ObservationIgnored private(set) var reading: Task<Void, Never>?

    enum Failure: Equatable, Sendable {
        /// `line` is the first that cannot be read.
        case notUTF8(line: Int)
        case notInChosenEncoding(line: Int)
        case rowTooLong(line: Int)
        case unreadable(String)
    }

    func open(_ url: URL) {
        self.url = url
        encoding = .utf8
        chosenHeader = nil
        chosenRemoval = nil
        chosenMarker = nil
        matches = []
        newTable?.name = CSVNames.table(ofFile: url.lastPathComponent, on: newTable?.driver ?? .postgres)
        outcome = nil
        read(delimiter: nil)
    }

    func choose(delimiter: Character) {
        self.delimiter = delimiter
        read(delimiter: delimiter)
    }

    func choose(encoding: CSVFile.Encoding) {
        self.encoding = encoding
        // Nothing could be read before, so the delimiter was not found yet.
        read(delimiter: file == nil ? nil : delimiter)
    }

    /// Off the main actor, since a large file takes a while. Another choice
    /// stops the reading before it.
    private func read(delimiter: Character?) {
        guard let url else { return }
        let encoding = encoding
        reading?.cancel()
        isReading = true
        reading = Task {
            let read = await Self.read(url, encoding: encoding, delimiter: delimiter)
            guard !Task.isCancelled else { return }
            isReading = false
            let columns = sourceColumns
            switch read {
            case .success(let file):
                self.file = file
                self.delimiter = file.delimiter
                self.encoding = file.encoding
                failure = nil
            case .failure(let error):
                file = nil
                failure = switch error {
                case let text as CSVFile.UndecodableText:
                    encoding == .utf8 ? .notUTF8(line: text.line) : .notInChosenEncoding(line: text.line)
                case let row as CSVFile.RecordTooLong: .rowTooLong(line: row.line)
                default: .unreadable(error.localizedDescription)
                }
            }
            findHeader()
            if columns != sourceColumns || targets.isEmpty { matchColumns() } else { readTypes() }
        }
    }

    private nonisolated static func read(
        _ url: URL, encoding: CSVFile.Encoding, delimiter: Character?
    ) async -> Result<CSVFile, any Error> {
        Result { try CSVFile(contentsOf: url, encoding: encoding, delimiter: delimiter) }
    }

    // MARK: - Rows

    /// The rows as they are imported, those of the file and the choices at the
    /// time of the call.
    var rows: CSVFile.Rows? {
        file?.rows(hasHeader: hasHeader, removesFormulaProtection: removesFormulaProtection)
    }

    /// The names of the columns, or their places where the file has none.
    var sourceColumns: [String] {
        firstRow.enumerated().map { index, name in
            hasHeader && !name.allSatisfy(\.isWhitespace) ? name : L("Column \(index + 1)")
        }
    }

    private var firstRow: [String] { file?.head.first.map { shown($0).fields } ?? [] }

    /// The first rows, each field as it is stored: nil for NULL.
    var previewRows: [[String?]] {
        let byColumn = Dictionary(uniqueKeysWithValues: mapping.map { ($0.csvIndex, $0) })
        return (file?.head ?? []).dropFirst(hasHeader ? 1 : 0).prefix(CSVFile.previewedRows).map { record in
            let record = shown(record)
            return (0..<max(record.fields.count, file?.columnCount ?? 0)).map { index in
                guard let column = byColumn[index] else { return index < record.fields.count ? record.fields[index] : "" }
                return column.text(in: record, nullMarker: nullMarker)
            }
        }
    }

    private func shown(_ record: CSVParser.Record) -> CSVParser.Record {
        removesFormulaProtection ? record.removingFormulaProtection() : record
    }

    // MARK: - Columns

    private(set) var table: SchemaObject?
    private var target = ImportTarget()
    private var definedColumns: [ColumnInfo] { target.columns }
    /// The table to make, when that is what was chosen.
    private(set) var newTable: ImportCSVNewTable?
    private(set) var isLoadingColumns = false
    /// Where a column of the file can go. DynamoDB defines the key alone and
    /// takes any other attribute with an item, so there the names in the file
    /// are columns too.
    var tableColumns: [ColumnInfo] {
        guard let newTable else { return knownColumns }
        return newTable.columns.indices.filter { newTable.columns[$0].isIncluded }.map { newTable.column(at: $0) }
    }
    private var knownColumns: [ColumnInfo] = []
    /// The table column that each column of the file goes into, nil for none.
    var targets: [String?] { newTable?.targets ?? matches }
    private var matches: [String?] = []
    private var chosenEmptyFields: [Int: CSVImporter.EmptyFieldValue] = [:]

    func choose(_ table: SchemaObject?, target: (SchemaObject) async -> ImportTarget) async {
        reset(to: table)
        isLoadingColumns = table != nil
        guard let table else { return }
        let found = await target(table)
        // Another table can have been chosen meanwhile.
        guard self.table?.id == table.id else { return }
        self.target = found
        isLoadingColumns = false
        findHeader()
        matchColumns()
    }

    /// The rows are to go into a table that does not exist yet.
    func chooseNewTable(schemas: [String]) {
        guard let driver else { return }
        reset(to: nil)
        isLoadingColumns = false
        let table = ImportCSVNewTable(driver: driver, file: url, schemas: schemas)
        table.readCharacterSet(characterSet)
        newTable = table
        findHeader()
        matchColumns()
    }

    private func reset(to table: SchemaObject?) {
        self.table = table
        newTable?.stop()
        newTable = nil
        target = ImportTarget()
        way = .add
        chosenKey = nil
        knownColumns = []
        matches = []
        outcome = nil
    }

    /// Whether the rows are being read for the types of a new table. In a
    /// file without rows there is nothing to read.
    var isReadingTypes: Bool {
        guard let newTable, let rows, rows.count > 0 else { return false }
        return newTable.profiles.isEmpty && newTable.failure == nil
    }

    private func readTypes(after delay: Duration = .zero) {
        newTable?.readTypes(of: rows, nullMarker: nullMarker, after: delay)
    }

    /// Without a table there is nothing to compare the first row with. A new
    /// one takes its names from it, unless a number or a date is among them.
    private func findHeader() {
        if newTable != nil {
            isHeaderFound = !firstRow.contains(where: CSVValueKind.isPlainlyAValue)
            return
        }
        isHeaderFound = definedColumns.isEmpty
            || firstRow.contains { name in definedColumns.contains { Self.isSame(name, $0.name) } }
    }

    /// Whether the person said that the first row holds the names of the
    /// columns. Otherwise it is a guess, and the row can be one of data.
    var isHeaderChosen: Bool { chosenHeader == true }

    /// The name of a column of the file as far as it is certain: the one in
    /// the first row when the person said that it has them, else that of the
    /// column of the chosen table that is found there.
    func certainName(of column: Int) -> String? {
        guard hasHeader, firstRow.indices.contains(column) else { return nil }
        let name = firstRow[column]
        guard !name.allSatisfy(\.isWhitespace) else { return nil }
        return isHeaderChosen ? name : definedColumns.first { Self.isSame(name, $0.name) }?.name
    }

    /// Whether the name of the table column `target` comes from the table or
    /// from a first row that the person said to have names.
    func isCertain(target: String) -> Bool { isHeaderChosen || definedColumns.contains { $0.name == target } }

    /// A table column takes one column of the file, so it leaves the one it
    /// had.
    func choose(target: String?, for column: Int) {
        if let target, let other = matches.firstIndex(of: target) { matches[other] = nil }
        matches[column] = target
        chosenEmptyFields[column] = nil
    }

    /// Finds the table column with the name of each column of the file. A
    /// spreadsheet has “First Name” where a table has `first_name`.
    private func matchColumns() {
        chosenEmptyFields = [:]
        let names = firstRow
        if let newTable {
            newTable.columns = CSVNames.columns(hasHeader ? names : names.map { _ in "" }, on: newTable.driver).map { .init(name: $0) }
            readTypes()
            return
        }
        matches = names.map { _ in nil }
        knownColumns = definedColumns
        guard hasHeader else { return }
        if driver == .dynamodb, !definedColumns.isEmpty {
            for name in names where !name.allSatisfy(\.isWhitespace) && !knownColumns.contains(where: { Self.isSame(name, $0.name) }) {
                knownColumns.append(
                    ColumnInfo(name: name, declaredType: "", isNullable: true, defaultValue: nil, isPrimaryKey: false)
                )
            }
        }
        let columns = knownColumns.map(\.name)
        let ways: [(String, String) -> Bool] = [
            { $0 == $1 }, { $0.caseInsensitiveCompare($1) == .orderedSame }, Self.isSame,
        ]
        for isSame in ways {
            for index in names.indices where matches[index] == nil {
                matches[index] = columns.first { !matches.contains($0) && isSame(names[index], $0) }
            }
        }
    }

    private nonisolated static func isSame(_ name: String, _ other: String) -> Bool {
        func plain(_ name: String) -> String {
            name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
                .filter { $0.isLetter || $0.isNumber }
        }
        let plainName = plain(name)
        return plainName.isEmpty ? name == other : plainName == plain(other)
    }

    private func tableColumn(for column: Int) -> ColumnInfo? {
        if let newTable { return newTable.columns[column].isIncluded ? newTable.column(at: column) : nil }
        return knownColumns.first { $0.name == matches[column] }
    }

    /// What the empty fields of a column can be stored as, none when it has
    /// no empty field or goes nowhere.
    func emptyFieldChoices(for column: Int) -> [CSVImporter.EmptyFieldValue] {
        guard let target = tableColumn(for: column), let fields = file?.emptyFields(in: column, hasHeader: hasHeader),
              !fields.isEmpty
        else { return [] }
        guard ColumnText.takesEmptyText(target.declaredType) else { return [.null] }
        return fields == [.bare, .quoted] ? [.asWritten, .null, .text] : [.null, .text]
    }

    func emptyFieldValue(for column: Int) -> CSVImporter.EmptyFieldValue {
        if let chosen = chosenEmptyFields[column] { return chosen }
        guard let file, let target = tableColumn(for: column) else { return .null }
        return .fitting(target, for: file.emptyFields(in: column, hasHeader: hasHeader))
    }

    func choose(emptyFields value: CSVImporter.EmptyFieldValue, for column: Int) { chosenEmptyFields[column] = value }

    var mapping: [CSVImporter.ColumnMapping] {
        targets.indices.compactMap { index in
            tableColumn(for: index).map {
                .init(
                    csvIndex: index, tableColumn: $0.name, catalogType: $0.declaredType,
                    emptyFields: emptyFieldValue(for: index), isTruthValue: newTable?.kind(of: index) == .trueOrFalse
                )
            }
        }
    }

    // MARK: - Rows that are in the table already

    /// `CSVImporter.Mode` before a key is chosen.
    enum Way: CaseIterable {
        case add, update, skip, replace

        var comparesKeys: Bool { self == .update || self == .skip }
    }

    private(set) var way = Way.add
    private var chosenKey: UniqueKey?

    /// What can be done with this table. Empty where there is no choice at
    /// all: DynamoDB has no transaction that a whole file fits in.
    var ways: [Way] {
        guard driver != .dynamodb, !definedColumns.isEmpty else { return [] }
        guard target.undoesRows == true else { return [.add] }
        return keys.isEmpty ? [.add, .replace] : Way.allCases
    }

    var keys: [UniqueKey] { target.keys ?? [] }
    var key: UniqueKey? { way.comparesKeys ? chosenKey ?? keys.first : nil }

    func isPrimary(_ key: UniqueKey) -> Bool {
        Set(key.columns) == Set(definedColumns.filter(\.isPrimaryKey).map(\.name))
    }

    /// A chosen way allows the same file once more: an update after an import
    /// that only added rows, for example. Without a `key` the chosen one
    /// stays.
    func choose(way: Way, key: UniqueKey? = nil) {
        self.way = way
        if let key { chosenKey = key }
        outcome = nil
    }

    var mode: CSVImporter.Mode {
        if let newTable { return .create(newTable.design) }
        return switch (way, key) {
        case (.update, let key?): .update(key: key.columns)
        case (.skip, let key?): .skip(key: key.columns)
        case (.replace, _): .replace
        default: .add
        }
    }

    /// Why some of the ways are missing.
    func missingWaysReason(bundle: Bundle = berryModuleBundle) -> String? {
        guard !ways.isEmpty, ways != Way.allCases else { return nil }
        switch (target.undoesRows, target.keys) {
        case (false?, _):
            return String(localized: "The storage engine of the table cannot undo an import, so rows can only be added.", bundle: bundle)
        case (nil, _):
            return String(localized: "The storage engine of the table could not be read, so rows can only be added.", bundle: bundle)
        case (_, nil):
            return String(
                localized: "The keys of the table could not be read, so its rows cannot be compared with those of the file.", bundle: bundle
            )
        case (_, _?):
            return String(
                localized: "The table has no primary key or unique constraint, so its rows cannot be compared with those of the file.",
                bundle: bundle
            )
        }
    }

    // MARK: - The import

    private(set) var outcome: ImportOutcome?
    /// The rows sent so far while an import runs, nil before the first.
    private(set) var rowsDone: Int?
    @ObservationIgnored private var importing: Task<Void, Never>?
    private(set) var isRunning = false

    var canImport: Bool {
        guard isFileReady, !mapping.isEmpty, !isRunning else { return false }
        // Imported again, the rows would be in the table twice. Another file
        // or table clears the outcome.
        return outcome?.kind != .done && (newTable == nil || newTable?.profiles.isEmpty == false)
    }

    /// Runs `body`, which gets a function to report the rows sent so far to.
    func run(_ body: @escaping @MainActor (@escaping @Sendable (Int) -> Void) async -> ImportOutcome) {
        guard canImport else { return }
        isRunning = true
        outcome = nil
        importing = Task {
            outcome = await body { count in
                Task { @MainActor in if self.isRunning { self.rowsDone = max(count, self.rowsDone ?? 0) } }
            }
            isRunning = false
            rowsDone = nil
        }
    }

    func stop() { importing?.cancel() }

    /// What was said about the last import is no longer so.
    func forgetOutcome() { outcome = nil }

    /// The rows can be written as they were read, or with `notes` said.
    var isFileReady: Bool { !isReading && file != nil && !notes().contains(where: \.isBlocking) }

    // MARK: - What is said about the file

    struct Note: Equatable, Hashable {
        let text: String
        /// The file has to be read in another way, or corrected, first.
        let isBlocking: Bool
    }

    func notes(bundle: Bundle = berryModuleBundle) -> [Note] {
        if let failure { return [Note(text: Self.text(of: failure, bundle: bundle), isBlocking: true)] }
        guard let file else { return [] }
        if let line = file.openQuoteLine {
            // The records behind the quote are missing, so nothing else that
            // could be said about them is certain.
            return [Note(text: String(
                localized: "A quote opens on line \(line) and is never closed, so the rows from there on cannot be told apart. Correct the line and choose the file again.",
                bundle: bundle
            ), isBlocking: true)]
        }
        guard let rows, rows.count > 0 else {
            let text = file.recordCount == 0
                ? String(localized: "The file is empty, so there is nothing to import.", bundle: bundle)
                : String(localized: "The file has one row, which is taken as the header, so there is nothing to import.", bundle: bundle)
            return [Note(text: text, isBlocking: true)]
        }
        var notes: [Note] = []
        if let long = file.longRecords {
            let what = String(
                localized: "Line \(long.line) holds more values (\(long.valueCount)) than the first line (\(file.columnCount)).",
                bundle: bundle
            )
            let next = String(
                localized: "If the columns in the preview look wrong, choose another delimiter. Otherwise put quotes around the value that contains the delimiter, and choose the file again.",
                bundle: bundle
            )
            notes.append(Note(text: Self.join(what, long, next, bundle: bundle), isBlocking: true))
        }
        if let short = file.shortRecords {
            let what = String(
                localized: "Line \(short.line) holds fewer values (\(short.valueCount)) than the first line (\(file.columnCount)).",
                bundle: bundle
            )
            let next = String(
                localized: "The missing values count as empty fields. If that is not right, correct the file and choose it again.",
                bundle: bundle
            )
            notes.append(Note(text: Self.join(what, short, next, bundle: bundle), isBlocking: false))
        }
        if let newTable {
            // After the import it exists because of it.
            let existing = outcome?.kind == .done ? [] : objects()
            let problems = newTable.problems(
                existing: existing, names: sourceColumns, emptyFields: { emptyFieldValue(for: $0) }, bundle: bundle
            )
            notes += problems.map { Note(text: $0, isBlocking: true) }
            if !hasHeader, chosenHeader == nil {
                notes.append(Note(text: String(
                    localized: "The first row holds a number or a date, so it is imported as a row and the columns are numbered. If it holds names, turn on “First row is header”.",
                    bundle: bundle
                ), isBlocking: false))
            }
            return notes
        }
        guard !definedColumns.isEmpty else { return notes }
        if !hasHeader, chosenHeader == nil {
            notes.append(Note(text: String(
                localized: "No column of the table has a name from the first row, so that row is imported too. If it holds names, turn on “First row is header”.",
                bundle: bundle
            ), isBlocking: false))
        }
        let left = targets.indices.filter { targets[$0] == nil }
        if !left.isEmpty {
            notes.append(Note(text: String(
                localized: "Not imported from the file: \(names(of: left)). To import a column, choose where it goes.", bundle: bundle
            ), isBlocking: false))
        }
        if let key {
            let missing = key.columns.filter { !targets.contains($0) }
            if !missing.isEmpty {
                let names = missing.map { "“\($0)”" }.joined(separator: ", ")
                notes.append(Note(text: String(
                    localized: "Rows are compared by the key, so choose a column of the file for each of its columns: \(names).",
                    bundle: bundle
                ), isBlocking: true))
            } else if way == .update, mapping.allSatisfy({ key.columns.contains($0.tableColumn) }) {
                notes.append(Note(text: String(
                    localized: "Only the key is imported, so there is nothing to update. Choose where another column goes.",
                    bundle: bundle
                ), isBlocking: true))
            }
        }
        let untyped = targets.indices.filter { index in
            targets[index] != nil && !definedColumns.contains { $0.name == targets[index] }
        }
        if !untyped.isEmpty {
            notes.append(Note(text: String(
                localized: "Stored as text, numbers too, since the table defines no type for them: \(names(of: untyped)).", bundle: bundle
            ), isBlocking: false))
        }
        return notes
    }

    private func names(of columns: [Int]) -> String {
        let names = sourceColumns
        return columns.prefix(10).map { "“\(names[$0])”" }.joined(separator: ", ") + (columns.count > 10 ? ", …" : "")
    }

    private static func join(_ what: String, _ odd: CSVFile.OddRecords, _ next: String, bundle: Bundle) -> String {
        guard odd.count > 1 else { return what + " " + next }
        let others = String(localized: "Other lines like it: \(odd.count - 1).", bundle: bundle)
        return [what, others, next].joined(separator: " ")
    }

    private static func text(of failure: Failure, bundle: Bundle) -> String {
        switch failure {
        case .notUTF8(let line):
            String(
                localized: "Line \(line) is not UTF-8 text. Choose the encoding the file was saved with and check the letters in the preview. Or save the file again as UTF-8, in Excel as “CSV UTF-8 (Comma delimited)”, and choose it again.",
                bundle: bundle
            )
        case .notInChosenEncoding(let line):
            String(localized: "Line \(line) cannot be read with this encoding. Choose another one.", bundle: bundle)
        case .rowTooLong(let line):
            String(
                localized: "The row that starts on line \(line) is longer than 256 MB, so a quote probably opens there and is never closed. Correct the line and choose the file again.",
                bundle: bundle
            )
        case .unreadable(let reason):
            String(localized: "The file could not be read: \(reason)", bundle: bundle)
        }
    }
}
