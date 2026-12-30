import BerryDiagram
import BerryDriverKit
import Foundation

extension TabFacts {
    /// Table by table in the words of `PlainTextWriter`, the one that is
    /// selected first and then those next to it.
    init(_ diagram: DiagramTabState, _ reader: TabReader) {
        guard let reading = diagram.reading else {
            let failure = diagram.reloadFailure.map { ["It could not be read: \(reader.error($0))"] } ?? []
            self.init(["A diagram of \(Self.subject(diagram.subject, reader))."] + (failure.isEmpty ? ["Nothing is loaded yet: it is still being read."] : failure))
            return
        }
        // What a person said is not the assistant's to know, only how much of it
        // there is.
        let confirmed = Set(reading.model.guesses.filter(\.isConfirmed).map(\.id))
        var known = reading.model
        known.guesses.removeAll { confirmed.contains($0.id) }
        let model = known
        var lines = ["A diagram of \(Self.subject(diagram.subject, reader)), read \(Self.time(reading.readAt))."]
        if diagram.isReading { lines.append("It is being read again.") }
        if let failure = diagram.reloadFailure { lines.append("Reading it again failed: \(reader.error(failure))") }
        guard reading.groups.isEmpty else {
            self.init(lines + Self.groupNotes(of: reading), Self.groups(of: reading))
            return
        }
        if !reading.tablesToChoose.isEmpty, model.tables.isEmpty {
            lines.append("It has \(reading.tablesToChoose.count) tables, too many for one diagram, so none is drawn. The person has to choose the one to start with.")
            self.init(lines, reading.tablesToChoose.map { table in
                Entry(.table, PlainTextWriter.name(of: table)) { "Table \(PlainTextWriter.name(of: table))" }
            })
            return
        }

        lines.append(Self.counts(of: model, confirmed: confirmed.count))
        if diagram.plan != nil {
            lines.append("Changes of its tables are planned on it and not applied. They are not given here: the tables are those of the database.")
        }
        switch reading.interruption {
        case .stopped?: lines.append("The reading was stopped, so tables or keys can be missing.")
        case .failed(let reason)?: lines.append("The reading failed, so tables or keys can be missing: \(reader.error(reason))")
        case nil: break
        }
        if !reading.omittedTables.isEmpty {
            let names = reading.omittedTables.prefix(50).map { PlainTextWriter.name(of: $0) }.joined(separator: ", ")
            lines.append("Left out of the diagram for want of room: \(Kind.table.count(reading.omittedTableCount)), such as \(names).")
        }
        if !reading.choice.removed.isEmpty { lines.append("The person took \(Kind.table.count(reading.choice.removed.count)) off the diagram.") }
        if reading.unnamedParentCount > 0 {
            lines.append("Of \(Kind.key.count(reading.unnamedParentCount)) this account may not see the table referred to.")
        }
        if !model.tablesWithHiddenKeys.isEmpty {
            let tables = Kind.table.count(model.tablesWithHiddenKeys.count)
            lines.append("Foreign keys of \(tables) are not drawn, because this account cannot see all of their columns.")
        }
        let absent = model.absentParents(of: model.relationships)
        if !absent.isEmpty {
            let names = absent.prefix(50).map { PlainTextWriter.name(of: $0) }.joined(separator: ", ")
            lines.append("Keys lead to \(Kind.table.count(absent.count)) not on the diagram: \(names).")
        }
        if let path = diagram.path { lines.append("It shows the way by keys between \(PlainTextWriter.name(of: path.start)) and \(PlainTextWriter.name(of: path.end)): \(Self.names(path.names)).") }
        var selection = Self.selection(diagram.selection, in: model, board: diagram.board, reader)
        // Of several, `model` has only those that nobody confirmed.
        if case .keys(let ids)? = diagram.selection, !ids.isEmpty, confirmed.isSuperset(of: ids) {
            selection = (["Selected: a relationship that a person confirmed. Between which tables is not given here."], [])
        }
        lines += selection.lines
        lines += Self.areas(of: diagram.board, in: model, reader)

        let writer = PlainTextWriter(model, detail: .all, omittedTableCount: reading.omittedTableCount)
        let first = selection.tables.isEmpty ? [reading.root].compactMap(\.self) : selection.tables
        let order = Self.order(from: first, in: model)
        let last = model.tables.count
        // Two tables at one distance stay in the order of the text.
        let tables = writer.tables.enumerated()
            .map { (rank: order[$1.id] ?? last, place: $0, table: $1) }
            .sorted { ($0.rank, $0.place) < ($1.rank, $1.place) }
        let entries = tables.map { item in Entry(.table, PlainTextWriter.name(of: item.table.ref)) { writer.text(of: item.table) } }
        self.init(lines, Self.notes(of: diagram.board, in: model, selected: diagram.selection, reader) + entries)
    }

    static func subject(_ subject: DiagramSubject, _ reader: TabReader) -> String {
        switch subject {
        case .table(let table): "the table \(name(table.database, table.name)) and the tables next to it"
        case .schema(_, let schema, _): "the schema \(name(schema))"
        case .group(let tables, let group, let schema, _):
            "\(tables.count) tables" + (schema.map { " of the schema \(name($0))" } ?? "") + ", called \(name(group))"
        case .saved(_, let tables, let saved, _):
            "\(tables.count) tables, saved as \(reader.keepsOwnText ? name(saved) : reader.words(saved))"
        }
    }

    private static func counts(of model: DiagramModel, confirmed: Int) -> String {
        var words = "It has \(Kind.table.count(model.tables.count)) and \(Kind.key.count(model.relationships.count))."
        if model.relationships.isEmpty { words += " No foreign key is declared between or from these tables." }
        let basis = "by names and by joins in views and past queries"
        switch model.guesses.count {
        case 0: break
        case 1: words += " 1 more relationship is a guess of the app \(basis). The database does not declare it."
        case let count: words += " \(count) more relationships are guesses of the app \(basis). The database does not declare them."
        }
        if confirmed > 0 {
            let relationships = confirmed == 1 ? "1 relationship" : "\(confirmed) relationships"
            words += " A person confirmed \(relationships) that no foreign key declares. Between which tables is not given here."
        }
        return words
    }

    // MARK: Groups

    private static func groupNotes(of reading: DiagramReading) -> [String] {
        ["It has \(reading.tablesToChoose.count) tables, too many for one diagram, so it shows \(Kind.group.count(reading.groups.count)) of tables with similar names or with keys to each other. Columns are not read."]
    }

    private static func groups(of reading: DiagramReading) -> [Entry] {
        let model = reading.model
        func title(_ id: DiagramNodeID) -> String { reading.groups[id]?.name ?? "other tables" }
        return model.tables.compactMap { card in
            guard let group = reading.groups[card.id] else { return nil }
            // Also found by the name of a table in it.
            let words = ([title(card.id)] + group.tables.map(\.name)).joined(separator: "\n")
            return Entry(.group, words) {
                var lines = ["Group \(title(card.id)): \(Kind.table.count(group.tables.count))"]
                if !group.mostReferenced.isEmpty { lines.append("  most referred to: \(names(group.mostReferenced))") }
                for line in model.relationships where line.child == card.id || line.parent == card.id {
                    guard let keys = line.keyCount else { continue }
                    let isChild = line.child == card.id
                    let other = title(isChild ? line.parent : line.child)
                    let (there, back) = isChild ? (keys.there, keys.back) : (keys.back, keys.there)
                    lines.append("  \(Kind.key.count(there)) to \(other), \(back) from it")
                }
                lines.append("  tables: \(names(group.tables.map(\.name)))")
                return lines.joined(separator: "\n")
            }
        }
    }

    // MARK: What is selected

    private static func selection(
        _ target: DiagramTarget?, in model: DiagramModel, board: DiagramBoard?, _ reader: TabReader
    ) -> (lines: [String], tables: [DiagramNodeID]) {
        func name(_ id: DiagramNodeID) -> String? {
            model.tables.first { $0.id == id }.map { PlainTextWriter.name(of: $0.ref) }
        }
        switch target {
        case nil: return ([], [])
        case .table(let id)?:
            guard let table = name(id) else { return ([], []) }
            return (["Selected: the table \(table)."], [id])
        case .keys(let ids)?:
            let keys = model.lines.filter { ids.contains($0.id) }
            guard !keys.isEmpty else { return ([], []) }
            let words = keys.map { key in
                let columns = names(key.constraint.pairs.map(\.column))
                let parent = key.constraint.isTargetKnown ? PlainTextWriter.name(of: key.constraint.target) : "a table that this account may not see"
                return "\(PlainTextWriter.name(of: key.constraint.source)) (\(columns)) to \(parent)" + (key.isLikely ? ", a guess" : "")
            }
            return (["Selected: the relationship from \(words.joined(separator: "; from "))."], keys.flatMap { [$0.child, $0.parent] })
        case .note(let id)?:
            guard let note = board?.notes.first(where: { $0.id == id }) else { return ([], []) }
            let table = note.table.flatMap { name($0) }.map { " about the table \($0)" } ?? ""
            return (["Selected: a note\(table)."], [note.table].compactMap(\.self))
        case .area(let id)?:
            guard let area = board?.areas.first(where: { $0.id == id }) else { return ([], []) }
            let tables = model.tables.map(\.id).filter(area.tables.contains)
            return (["Selected: the area \(reader.words(area.title)) with \(Kind.table.count(tables.count))."], tables)
        }
    }

    /// How many lines away from one of `first` each table is.
    private static func order(from first: [DiagramNodeID], in model: DiagramModel) -> [DiagramNodeID: Int] {
        var next: [DiagramNodeID: [DiagramNodeID]] = [:]
        for line in model.lines {
            next[line.child, default: []].append(line.parent)
            next[line.parent, default: []].append(line.child)
        }
        var distance: [DiagramNodeID: Int] = [:], reached = first, steps = 0
        while !reached.isEmpty {
            var further: [DiagramNodeID] = []
            for table in reached where distance[table] == nil {
                distance[table] = steps
                further += next[table] ?? []
            }
            reached = further
            steps += 1
        }
        return distance
    }

    // MARK: What a person wrote on it

    private static func areas(of board: DiagramBoard?, in model: DiagramModel, _ reader: TabReader) -> [String] {
        (board?.areas ?? []).map { area in
            let tables = model.tables.filter { area.tables.contains($0.id) }.map(\.ref.name)
            return "Area \(reader.words(area.title)): \(names(tables))."
        }
    }

    private static func notes(
        of board: DiagramBoard?, in model: DiagramModel, selected: DiagramTarget?, _ reader: TabReader
    ) -> [Entry] {
        let notes = board?.notes ?? []
        let ordered = notes.filter { selected == .note($0.id) } + notes.filter { selected != .note($0.id) }
        return ordered.map { note in
            let table = note.table.flatMap { id in model.tables.first { $0.id == id }?.ref }
            return Entry(.note, nil) {
                let about = table.map { " about the table \(PlainTextWriter.name(of: $0))" } ?? ""
                return "Note\(about): \(reader.words(note.text))"
            }
        }
    }

    // MARK: Mermaid

    /// A diagram that is drawn from a text, which came from the assistant or
    /// from the clipboard.
    init(_ mermaid: MermaidTabState, _ reader: TabReader) {
        let kind = mermaid.source.trimmingCharacters(in: .whitespacesAndNewlines).prefix { !$0.isWhitespace }
        self.init(["A diagram drawn from a Mermaid text of \(mermaid.source.count) characters."], [
            Entry(.text, "mermaid \(kind)") { reader.words(mermaid.source, limit: TabFacts.limit) },
        ])
    }
}

extension TabFacts.Kind {
    static let key = Self("foreign key")
    static let group = Self("group")
    static let note = Self("note")
    static let text = Self("text")
}
