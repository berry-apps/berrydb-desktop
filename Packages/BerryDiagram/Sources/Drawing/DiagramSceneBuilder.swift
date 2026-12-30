import BerryDriverKit
import CoreGraphics

extension DiagramScene {
    /// - Parameters:
    ///   - layout: a layout of `model`, made with the same `measuring`.
    ///   - root: the table the diagram was opened from.
    public init(
        _ layout: DiagramLayoutResult, of model: DiagramModel, root: DiagramNodeID? = nil,
        labels: DiagramLabels = .english, measuring: some DiagramTextMeasuring
    ) {
        let tables = Dictionary(model.tables.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let relationships = Dictionary(model.lines.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let schemas = Set(model.tables.map { ($0.ref.database ?? "").spelledOut }).sorted()

        let names = Dictionary(grouping: tables.values, by: \.ref.name.spelledOut)

        // A line starts at the first column of its key, which leaves no room
        // for the mark there. A key that shares this column has it at the next.
        var drawn: [DiagramNodeID: Set<String>] = [:]
        for key in layout.routes.compactMap({ relationships[$0.id] }) {
            if let column = key.constraint.pairs.first?.column { drawn[key.child, default: []].insert(column.spelledOut) }
        }
        var open: [DiagramNodeID: [String: [String]]] = [:]
        // A guess is made between tables that are here, and a confirmed line
        // can lead to one that is not.
        for key in model.lines where tables[key.parent] == nil && key.constraint.isTargetKnown {
            let columns = key.constraint.pairs.map(\.column.spelledOut)
            if let column = columns.first(where: { drawn[key.child]?.contains($0) != true }) {
                open[key.child, default: [:]][column, default: []].append(key.id)
            }
        }

        cards = layout.cards.compactMap { card in
            tables[card.id].map { table in
                Card(
                    card, table, open: open[card.id] ?? [:], isRoot: card.id == root,
                    group: schemas.count > 1 ? schemas.firstIndex(of: (table.ref.database ?? "").spelledOut) : nil,
                    isNameShared: (names[table.ref.name.spelledOut] ?? []).count > 1, labels: labels, measuring: measuring
                )
            }
        }
        let lines = TrunkBuilder.trunks(of: layout.routes, relationships)
        trunks = lines.all
        let listed = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, $0.rows.map(\.name.string.spelledOut)) })
        links = relationships.mapValues { key in
            func rows(_ columns: [String], of table: DiagramNodeID) -> [DiagramNodeID: Set<Int>] {
                let names = Set(columns.map(\.spelledOut))
                return listed[table].map { rows in [table: Set(rows.indices.filter { names.contains(rows[$0]) })] } ?? [:]
            }
            let pairs = key.constraint.pairs
            return Link(
                line: lines.alone[key.id], ends: [key.child, key.parent],
                rows: rows(pairs.map(\.column), of: key.child)
                    .merging(rows(pairs.compactMap(\.referencedColumn), of: key.parent)) { $0.union($1) }
            )
        }

        var importance: [DiagramNodeID: Int] = [:]
        for route in layout.routes {
            guard let relationship = relationships[route.id] else { continue }
            importance[relationship.parent, default: 0] += 1
            importance[relationship.child, default: 0] += 1
        }
        let weights = cards.map { (importance[$0.id] ?? 0) + ($0.isRoot ? layout.routes.count : 0) }
        cardsByImportance = cards.indices.sorted { (-weights[$0], $0) < (-weights[$1], $1) }

        size = layout.size
        gridTitle = layout.unrelatedFrame.map { grid in
            Text(string: labels.noRelationships, role: .footnote, x: grid.minX, width: grid.width, middle: grid.minY + 12)
        }
        badges = Self.badges(of: model, cards: cards, links: links)
    }
}

extension DiagramScene.Card {
    /// - Parameter open: the keys with a mark, by the column it is beside.
    fileprivate init(
        _ card: DiagramLayoutResult.Card, _ table: DiagramTable, open: [String: [String]], isRoot: Bool, group: Int?, isNameShared: Bool,
        labels: DiagramLabels, measuring: some DiagramTextMeasuring
    ) {
        let margin = CGFloat(CardShape.margin), rowHeight = CGFloat(CardShape.rowHeight)
        let left = card.frame.minX + margin
        let room = card.frame.width - 2 * margin
        let schemaName = card.headerHeight > CGFloat(CardShape.headerHeight) ? table.ref.database : nil

        id = card.id
        frame = card.frame
        headerHeight = card.headerHeight
        self.isRoot = isRoot
        self.group = group
        self.isNameShared = isNameShared
        schema = schemaName.map {
            .init(string: $0, role: .schemaName, x: left, width: room, middle: card.frame.minY + 13)
        }
        name = .init(
            string: table.ref.name, role: .tableName, x: left, width: room,
            middle: card.frame.minY + (schemaName == nil ? card.headerHeight / 2 : 27)
        )

        func middle(ofRow row: Int) -> CGFloat {
            card.frame.minY + card.headerHeight + rowHeight * CGFloat(row) + rowHeight / 2
        }
        let nameLeft = left + CGFloat(CardShape.symbolWidth)
        let columnRoom = room - CGFloat(CardShape.symbolWidth)
        rows = card.columns.enumerated().map { row, index in
            let column = table.columns[index]
            let type = column.type + (column.isNullable ? "?" : "")
            let role = column.isPrimaryKey ? DiagramTextRole.primaryKeyName : .columnName
            let widths = Self.divide(
                columnRoom, name: measuring.width(of: column.name, as: role), type: measuring.width(of: type, as: .columnType)
            )
            return .init(
                name: .init(string: column.name, role: role, x: nameLeft, width: widths.name, middle: middle(ofRow: row)),
                type: .init(
                    string: type, role: .columnType, x: left + room - widths.type, width: widths.type,
                    middle: middle(ofRow: row)
                ),
                symbol: Self.symbol(of: column),
                isListedForKey: column.isPrimaryKey || column.isForeignKey
            )
        }

        openEnds = rows.compactMap { row in
            open[row.name.string.spelledOut].map { .init(middle: row.name.middle, keys: $0.sorted()) }
        }

        let note: String? = switch table.state {
        case .loading: labels.readingColumns
        case .noAccess: labels.noPermission
        case .missing: labels.noLongerExists
        case .failed(let reason): reason
        case .group: nil
        case .loaded:
            if card.isExpanded { labels.fewerColumns } else {
                card.hiddenColumnCount > 0 ? labels.moreColumns(card.hiddenColumnCount) : nil
            }
        }
        // A card of the names alone has no room for one.
        let hasRoom = card.frame.maxY > middle(ofRow: card.columns.count)
        footnote = hasRoom ? note.map {
            .init(string: $0, role: .footnote, x: left, width: room, middle: middle(ofRow: card.columns.count))
        } : nil
        columnsToggle = footnote == nil || table.state != .loaded ? nil : card.isExpanded ? .fewer : .more
    }

    private static func symbol(of column: DiagramColumn) -> DiagramScene.KeySymbol? {
        if column.isPrimaryKey { return column.isForeignKey ? .primaryAndForeign : .primary }
        return column.isForeignKey ? .foreign : nil
    }

    /// The room for the name and the type of a column. The name is what the
    /// reader looks for, so a long type gives way first, down to two fifths.
    private static func divide(_ room: CGFloat, name: CGFloat, type: CGFloat) -> (name: CGFloat, type: CGFloat) {
        let shared = room - CGFloat(CardShape.typeGap)
        let typeRoom = min(type, max(shared - name, (shared * 0.4).rounded(.down)))
        return (min(name, shared - typeRoom), typeRoom)
    }
}
