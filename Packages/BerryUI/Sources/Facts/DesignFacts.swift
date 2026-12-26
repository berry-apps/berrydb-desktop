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
            Entry(.index, index.name) { "Index \(Self.name(index.name)) on (\(Self.names(index.columns)))" + (index.isUnique ? ", unique" : "") }
        }
        entries += design.foreignKeys.map { key in
            Entry(.key, key.column) {
                "Foreign key \(Self.name(key.column)) to \(Self.name(key.referencedSchema, key.referencedTable)) (\(Self.name(key.referencedColumn)))"
            }
        }
        self.init(lines, entries)
    }

    private static func column(_ column: ColumnDesign, _ reader: TabReader, _ known: [String]) -> String {
        var words = ["Column \(name(column.name)) \(typeName(column.type))"]
        if column.isPrimaryKey { words.append("primary key") }
        if !column.isNullable { words.append("not null") }
        if let value = column.defaultValue, !value.isEmpty { words.append("default \(reader.own(value, knowing: known))") }
        return words.joined(separator: ", ")
    }

    /// By the ids, which an element keeps while it is edited.
    private static func changes(from old: TableDesign, to new: TableDesign) -> [String] {
        func compare<Element: Identifiable & Equatable>(_ kind: Kind, _ old: [Element], _ new: [Element], name: (Element) -> String) -> [String] {
            var lines: [String] = []
            let added = new.filter { element in !old.contains { $0.id == element.id } }
            let removed = old.filter { element in !new.contains { $0.id == element.id } }
            let changed = new.filter { element in old.contains { $0.id == element.id && $0 != element } }
            for (word, elements) in [("Added", added), ("Removed", removed), ("Changed", changed)] where !elements.isEmpty {
                lines.append("\(word): \(kind.count(elements.count)), \(names(elements.map(name))).")
            }
            return lines
        }
        var lines = ["Edited and not applied yet."]
        lines += compare(.column, old.columns, new.columns) { $0.name }
        lines += compare(.index, old.indexes, new.indexes) { $0.name }
        lines += compare(.key, old.foreignKeys, new.foreignKeys) { $0.column }
        return lines
    }

    // MARK: Import

    /// A file and the table it goes to. Its first row counts as names once
    /// one of them is that of a table column. Before that it can be a row of
    /// data, whatever the switch in the tab says.
    init(_ model: ImportCSVModel?, _ reader: TabReader) {
        var lines = ["The import of a CSV file into a table."]
        guard let model, let url = model.url else {
            self.init(lines + ["No file is chosen yet."])
            return
        }
        lines.append("File: \(Self.name(url.lastPathComponent)).")
        if model.isReading { lines.append("The file is being read.") }
        switch model.failure {
        case nil: break
        case .notUTF8(let line)?: lines.append("Line \(line) of the file is not UTF-8.")
        case .notInChosenEncoding(let line)?: lines.append("Line \(line) of the file is not in the chosen encoding.")
        case .rowTooLong(let line)?: lines.append("The row in line \(line) of the file is too long.")
        case .unreadable(let reason)?: lines.append("The file cannot be read: \(reader.error(reason))")
        }
        let hasNames = model.hasHeader && model.targets.contains { $0 != nil }
        lines.append(hasNames ? "The first row has the names of the columns." : "The columns are numbered here: nothing tells that the first row has their names.")
        lines.append(model.table.map { "Goes to the table \(Self.name($0.database, $0.name))." } ?? "No table is chosen yet.")
        lines.append("The rows of the file are not given.")
        let sources = model.sourceColumns
        let entries = sources.indices.map { index in
            let source = hasNames ? sources[index] : "number \(index + 1)"
            return Entry(.column, source) {
                let target = model.targets.indices.contains(index) ? model.targets[index] : nil
                return "Column \(Self.name(source)) of the file goes to " + (target.map { Self.name($0) } ?? "no column of the table")
            }
        }
        self.init(lines, entries)
    }
}

extension TabFacts.Kind {
    static let statement = Self("statement")
}
