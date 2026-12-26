import BerryCore
import BerryDriverKit
import Foundation
import Observation

/// A table that an import makes before it adds the rows: a column for each of
/// the file, with a name the server takes and the type that all its values
/// fit.
@MainActor
@Observable
final class ImportCSVNewTable {
    struct Column {
        var name: String
        /// Nil for the kind that fits the values.
        var chosenKind: CSVValueKind?
        var isIncluded = true
        var isNullable = true
        var isKey = false
    }

    let driver: DriverID
    /// Nil on an engine without schemas.
    var schema: String?
    var name: String
    var columns: [Column] = []

    /// What the values of each column have in common, empty until the whole
    /// file was read for it.
    private(set) var profiles: [CSVColumnProfile] = []
    private(set) var failure: String?
    /// The reading in progress or the last one, for tests to wait for.
    @ObservationIgnored private(set) var profiling: Task<Void, Never>?
    /// The character set of a text that names none, nil until it is known.
    private(set) var characterSet: String?
    @ObservationIgnored private(set) var characterSetReading: Task<Void, Never>?

    init(driver: DriverID, file: URL?, schemas: [String]) {
        self.driver = driver
        name = CSVNames.table(ofFile: file?.lastPathComponent ?? "", on: driver)
        // Where the server itself puts a table without a schema.
        schema = schemas.first { $0 == "public" || $0 == "dbo" } ?? schemas.first
    }

    /// Off the main actor, since a large file takes a while. Another choice
    /// about how the file is read stops the reading before it.
    func readTypes(of rows: CSVFile.Rows?, nullMarker: String, after delay: Duration = .zero) {
        stop()
        profiles = []
        failure = nil
        let count = columns.count
        guard let rows, rows.count > 0 else { return }
        profiling = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            let found = await Self.profiles(of: rows, columnCount: count, nullMarker: nullMarker)
            guard !Task.isCancelled else { return }
            switch found {
            case .success(let profiles): self.profiles = profiles
            case .failure(let error): failure = writeFailureMessage(error)
            }
        }
    }

    func stop() { profiling?.cancel() }

    func readCharacterSet(_ read: @escaping @MainActor () async -> String?) {
        guard driver == .mysql else { return }
        characterSetReading = Task { characterSet = await read() }
    }

    private nonisolated static func profiles(
        of rows: CSVFile.Rows, columnCount: Int, nullMarker: String
    ) async -> Result<[CSVColumnProfile], any Error> {
        Result { try CSVColumnProfile.all(of: rows, columnCount: columnCount, nullMarker: nullMarker) }
    }

    // MARK: - Columns

    /// The kinds that the engine has a type for.
    func kinds(of index: Int) -> [CSVValueKind] { CSVValueKind.allCases.filter { type(of: index, as: $0) != nil } }

    func kind(of index: Int) -> CSVValueKind {
        columns[index].chosenKind ?? (profiles.indices.contains(index) ? profiles[index].likelyKind(on: driver) : .text)
    }

    func type(of index: Int, as kind: CSVValueKind) -> String? {
        profile(of: index).type(for: kind, on: driver, isKey: columns[index].isKey)
    }

    private func profile(of index: Int) -> CSVColumnProfile {
        profiles.indices.contains(index) ? profiles[index] : CSVColumnProfile()
    }

    private var included: [Int] { columns.indices.filter { columns[$0].isIncluded } }

    /// The column that each one of the file goes into, nil for none.
    var targets: [String?] { columns.map { $0.isIncluded ? $0.name : nil } }

    func column(at index: Int) -> ColumnInfo {
        let column = columns[index]
        return ColumnInfo(
            name: column.name, declaredType: type(of: index, as: kind(of: index)) ?? "",
            isNullable: column.isNullable && !column.isKey, defaultValue: nil, isPrimaryKey: column.isKey
        )
    }

    var design: TableDesign {
        TableDesign(name: name, database: schema, columns: included.map { index in
            let info = column(at: index)
            let declared = profile(of: index).declaration(
                for: kind(of: index), on: driver, isKey: info.isPrimaryKey, characterSet: characterSet
            )
            return ColumnDesign(
                name: info.name, type: declared ?? "", isNullable: info.isNullable, isPrimaryKey: info.isPrimaryKey
            )
        })
    }

    /// What tells two names apart. PostgreSQL keeps `"Orders"` beside `orders`
    /// (https://www.postgresql.org/docs/current/sql-syntax-lexical.html#SQL-SYNTAX-IDENTIFIERS).
    /// Elsewhere it takes a setting of the server, if it can be had at all
    /// (https://dev.mysql.com/doc/refman/8.4/en/identifier-case-sensitivity.html).
    private func distinct(_ name: String) -> String { driver == .postgres ? name : name.lowercased() }

    /// Whether `object` takes the name of this table. On SQL Server a routine
    /// does so too: it is an object of the schema like a table
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-objects-transact-sql),
    /// where its name has to be unique
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-function-transact-sql).
    /// `aProcedureTakesItsName` and `aFunctionLeavesItsNameFree` are the tests
    /// that ask the servers.
    func isNamed(as object: SchemaObject) -> Bool {
        guard object.kind.isRelational || driver == .sqlserver, distinct(object.name) == distinct(name) else { return false }
        guard let schema, let other = object.database else { return true }
        return schema == other
    }

    // MARK: - What keeps the table from being made

    /// `names` are those of the columns in the file, and `emptyFields` tells
    /// what an empty field of a column is stored as.
    func problems(
        existing: [SchemaObject], names: [String], emptyFields: (Int) -> CSVImporter.EmptyFieldValue, bundle: Bundle
    ) -> [String] {
        if let failure { return [failure] }
        var problems: [String] = []
        if name.allSatisfy(\.isWhitespace) {
            problems.append(String(localized: "The new table needs a name.", bundle: bundle))
        } else if existing.contains(where: { isNamed(as: $0) }) {
            problems.append(String(
                localized: "“\(name)” exists already, and an import never replaces a table. Choose another name, or choose the table as the target.",
                bundle: bundle
            ))
        }
        if included.isEmpty {
            problems.append(String(localized: "The new table needs a column.", bundle: bundle))
        }
        var taken: Set<String> = []
        for index in included {
            let column = columns[index].name
            if column.allSatisfy(\.isWhitespace) {
                problems.append(String(localized: "The column for “\(names[index])” needs a name.", bundle: bundle))
            } else if !taken.insert(distinct(column)).inserted {
                problems.append(String(localized: "Two columns are called “\(column)”.", bundle: bundle))
            }
            guard profiles.indices.contains(index) else { continue }
            if let problem = valueProblem(of: index, emptyFields: emptyFields(index), bundle: bundle) { problems.append(problem) }
        }
        return problems
    }

    private func valueProblem(of index: Int, emptyFields: CSVImporter.EmptyFieldValue, bundle: Bundle) -> String? {
        let column = columns[index], chosen = kind(of: index), profile = profiles[index]
        if let misfit = profile.misfits[chosen] {
            return String(
                localized: "Line \(misfit.line): “\(misfit.value)” in the column “\(column.name)” does not fit the type \(type(of: index, as: chosen) ?? ""). Choose another type, such as text.",
                bundle: bundle
            )
        }
        if column.isKey || !column.isNullable, let line = profile.firstNullLine(emptyFields: emptyFields) {
            return String(
                localized: "Line \(line) has no value for the column “\(column.name)”, which does not take NULL.", bundle: bundle
            )
        }
        if column.isKey, chosen == .text, let long = profile.tooLongForKey(on: driver) {
            return String(
                localized: "Line \(long.line): the text in the column “\(column.name)” is longer than the \(long.limit) characters that a key can have.",
                bundle: bundle
            )
        }
        return nil
    }
}
