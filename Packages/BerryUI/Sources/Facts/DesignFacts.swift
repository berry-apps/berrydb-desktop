import BerryCore
import BerryDriverKit
import Foundation

extension TabFacts {
    /// What a designer holds and the statements that would apply it.
    /// - Parameter statements: Empty when a change cannot be written.
    init(_ draft: TableDesignDraft, statements: [String], review: AlterationReview, _ reader: TabReader) {
        let design = draft.design, original = draft.original
        let title = Self.name(design.database, design.name)
        var lines = [draft.createsTable
            ? "The designer of a new table" + (design.name.isEmpty ? ", which has no name yet." : ", \(title).")
            : "The designer of the table \(title)."]
        if draft.createsTable {
            lines.append("Nothing is created yet.")
        } else if !draft.hasEdits {
            lines.append("Nothing is changed: it shows the table as it was read.")
        } else {
            lines += Self.changes(from: original, to: design)
        }
        if !review.droppedColumns.isEmpty { lines.append("Deletes these columns with their values: \(Self.names(review.droppedColumns)).") }
        if !review.blocked.isEmpty { lines.append("\(review.blocked.count) edits cannot be applied on this server or are not filled in, so no statement is written.") }

        var known: [String] = [design.name, original.name]
        for table in [design, original] {
            known += table.columns.map(\.name)
            known += table.indexes.map(\.name)
        }
        var entries = statements.map { sql in
            Entry(.statement, "statement") { "Statement that would run, and has not: \(reader.own(sql, knowing: known))" }
        }
        entries += design.columns.map { column in Entry(.column, column.name) { Self.column(column, reader, known) } }
        entries += design.indexes.map { index in
            Entry(.index, index.name) {
                let notes = (index.isUnique ? ", unique" : "") + (index.isIncomplete ? ", incomplete and used by no query" : "")
                return "Index \(Self.name(index.name)) on (\(Self.names(index.columns)))" + notes
            }
        }
        entries += design.foreignKeys.map { key in
            Entry(.key, Self.columns(of: key)) {
                let referenced = Self.names(key.pairs.map(\.referencedColumn))
                return "Foreign key \(Self.columns(of: key)) to \(Self.name(key.referencedSchema, key.referencedTable)) (\(referenced))"
            }
        }
        entries += (design.checks ?? []).map { check in
            Entry(.check, check.name.isEmpty ? nil : check.name) {
                "Check \(Self.title(of: check))" + (check.isRead ? ": \(reader.own(check.condition, knowing: known))" : ", whose condition could not be read")
            }
        }
        self.init(lines, entries)
    }

    private static func title(of check: CheckDesign) -> String { check.name.isEmpty ? "without a name" : name(check.name) }

    private static func columns(of key: ForeignKeyDesign) -> String { names(key.pairs.map(\.column)) }

    private static func column(_ column: ColumnDesign, _ reader: TabReader, _ known: [String]) -> String {
        var words = ["Column \(name(column.name)) \(typeName(column.type))"]
        if column.isPrimaryKey { words.append("primary key") }
        if !column.isNullable { words.append("not null") }
        if let value = column.defaultValue, !value.isEmpty { words.append("default \(reader.own(value, knowing: known))") }
        return words.joined(separator: ", ")
    }

    /// By the ids, which an element keeps while it is edited.
    private static func changes(from old: TableDesign, to new: TableDesign) -> [String] {
        func compare<Element: Identifiable & Equatable>(_ kind: Kind, _ old: [Element], _ new: [Element], title: (Element) -> String) -> [String] {
            var lines: [String] = []
            let added = new.filter { element in !old.contains { $0.id == element.id } }
            let removed = old.filter { element in !new.contains { $0.id == element.id } }
            let changed = new.filter { element in old.contains { $0.id == element.id && $0 != element } }
            for (word, elements) in [("Added", added), ("Removed", removed), ("Changed", changed)] where !elements.isEmpty {
                lines.append("\(word): \(kind.count(elements.count)), \(elements.map(title).joined(separator: ", ")).")
            }
            return lines
        }
        var lines = ["Edited and not applied yet."]
        lines += compare(.column, old.columns, new.columns) { name($0.name) }
        lines += compare(.index, old.indexes, new.indexes) { name($0.name) }
        lines += compare(.key, old.foreignKeys, new.foreignKeys) { columns(of: $0) }
        lines += compare(.check, old.checks ?? [], new.checks ?? []) { title(of: $0) }
        return lines
    }

    // MARK: Import

    /// A file and the table it goes to. The app guesses whether the first row
    /// has names. It can be a row of data, so a field of it is given only when
    /// the person said that it is a name, or the table has that name.
    init(_ model: ImportCSVModel?, _ reader: TabReader) {
        var lines = ["The import of a CSV file into a table."]
        guard let model, let url = model.url else {
            self.init(lines + ["No file is chosen yet."])
            return
        }
        // A person named the file, as they do a title.
        let file = url.lastPathComponent
        lines.append("File: \(reader.keepsOwnText ? Self.name(file) : reader.words(file)).")
        if model.isReading { lines.append("The file is being read.") }
        switch model.failure {
        case nil: break
        case .notUTF8(let line)?: lines.append("Line \(line) of the file is not UTF-8.")
        case .notInChosenEncoding(let line)?: lines.append("Line \(line) of the file is not in the chosen encoding.")
        case .rowTooLong(let line)?: lines.append("The row in line \(line) of the file is too long.")
        case .unreadable(let reason)?: lines.append("The file cannot be read: \(reader.error(reason))")
        }
        lines.append(model.isHeaderChosen
            ? "The user said that the first row has the names of the columns."
            : "A column is numbered here unless the table has the name in the first row, which can be a row of data.")
        if let table = model.newTable {
            // Its name is made from that of the file.
            let isNamed = reader.keepsOwnText && !table.name.isEmpty
            lines.append("Goes to a new table, which is made with the import" + (isNamed ? ": \(Self.name(table.name))." : "."))
        } else {
            lines.append(model.table.map { "Goes to the table \(Self.name($0.database, $0.name))." } ?? "No table is chosen yet.")
        }
        lines.append("The rows of the file are not given.")
        let entries = model.sourceColumns.indices.map { index in
            let source = model.certainName(of: index) ?? "number \(index + 1)"
            return Entry(.column, source) {
                let head = "Column \(Self.name(source)) of the file goes to "
                guard model.targets.indices.contains(index), let target = model.targets[index] else { return head + "no column of the table" }
                return head + (model.isCertain(target: target) ? Self.name(target) : "a new column")
            }
        }
        self.init(lines, entries)
    }
}

extension TabFacts.Kind {
    static let statement = Self("statement")
    static let check = Self("check")
}
