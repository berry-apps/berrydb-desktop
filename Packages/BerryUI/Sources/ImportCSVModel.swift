import BerryCore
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
}

/// The file an import takes its rows from: read again when its delimiter or
/// encoding is chosen, and what is said about it before anything is written.
@MainActor
@Observable
final class ImportCSVModel {
    private(set) var url: URL?
    /// The last file that could be read. While `isReading`, still the one
    /// before it.
    private(set) var file: CSVFile?
    private(set) var failure: Failure?
    private(set) var isReading = false
    private(set) var delimiter: Character = CSVFile.delimiters[0]
    private(set) var encoding = CSVFile.Encoding.utf8
    /// The file is not UTF-8, so its encoding is for the person to choose.
    private(set) var asksForEncoding = false
    var hasHeader = true
    /// The apostrophes an export put in front of formula characters are left
    /// out, so that an exported table is imported as it was. Nothing in the
    /// file says who wrote them, so the tab offers it whenever there are such
    /// values and shows the result in the preview. Until the person chooses,
    /// it is on for a file that looks like an export.
    var removesFormulaProtection: Bool {
        get { chosenRemoval ?? file?.isFormulaProtected ?? false }
        set { chosenRemoval = newValue }
    }
    /// Kept when the same file is read again with another delimiter or
    /// encoding.
    private var chosenRemoval: Bool?

    /// The reading in progress or the last one, for tests to wait for.
    @ObservationIgnored private(set) var reading: Task<Void, Never>?
    @ObservationIgnored private var readings = 0

    enum Failure: Equatable, Sendable {
        /// `line` is the first that is not UTF-8.
        case notUTF8(line: Int)
        case notInChosenEncoding
        case unreadable(String)
    }

    func open(_ url: URL) {
        self.url = url
        encoding = .utf8
        asksForEncoding = false
        chosenRemoval = nil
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

    /// Off the main actor, since a large file takes a while. A reading that
    /// was overtaken by another choice changes nothing.
    private func read(delimiter: Character?) {
        guard let url else { return }
        let encoding = encoding
        readings += 1
        let current = readings
        isReading = true
        reading = Task {
            let read = await Task.detached(priority: .userInitiated) {
                Result { try CSVFile(contentsOf: url, encoding: encoding, delimiter: delimiter) }
            }.value
            guard current == readings else { return }
            isReading = false
            switch read {
            case .success(let file):
                self.file = file
                self.delimiter = file.delimiter
                failure = nil
            case .failure(let error):
                file = nil
                failure = failure(for: error)
            }
        }
    }

    private func failure(for error: any Error) -> Failure {
        guard let undecodable = error as? CSVFile.UndecodableText else {
            return .unreadable(error.localizedDescription)
        }
        asksForEncoding = true
        return encoding == .utf8 ? .notUTF8(line: undecodable.line) : .notInChosenEncoding
    }

    // MARK: - Rows

    var rows: ArraySlice<CSVParser.Record> { file?.records.dropFirst(hasHeader ? 1 : 0) ?? [] }

    var sourceColumns: [String] {
        guard let first = file?.records.first else { return [] }
        if hasHeader { return shown(first).fields }
        return first.fields.indices.map { L("Column \($0 + 1)") }
    }

    /// The first rows as they are imported.
    var previewRows: [CSVParser.Record] {
        rows.prefix(8).map { shown($0) }
    }

    /// All rows as they are imported, those of the file and the choices at the
    /// time of the call. Made off the main actor.
    func rowsToImport() -> Task<[CSVParser.Record], Never> {
        let rows = rows
        let removes = removesFormulaProtection
        return Task.detached(priority: .userInitiated) {
            removes ? rows.map { $0.removingFormulaProtection() } : Array(rows)
        }
    }

    private func shown(_ record: CSVParser.Record) -> CSVParser.Record {
        removesFormulaProtection ? record.removingFormulaProtection() : record
    }

    /// The rows can be written as they were read, or with `notes` said.
    var canImport: Bool { !isReading && !rows.isEmpty && !notes().contains(where: \.isBlocking) }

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
        guard !rows.isEmpty else {
            let text = file.records.isEmpty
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
                localized: "The missing values are imported as NULL. If that is not right, correct the file and choose it again.",
                bundle: bundle
            )
            notes.append(Note(text: Self.join(what, short, next, bundle: bundle), isBlocking: false))
        }
        return notes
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
        case .notInChosenEncoding:
            String(localized: "The file cannot be read with this encoding. Choose another one.", bundle: bundle)
        case .unreadable(let reason):
            String(localized: "The file could not be read: \(reason)", bundle: bundle)
        }
    }
}
