import BerryDriverKit
import CoreGraphics

/// What the cards of a diagram list besides the columns that take part in a
/// key.
public struct CardContent: Sendable, Equatable {
    public var detail: DiagramDetail
    /// The table the diagram was opened from, which lists its other columns
    /// too, up to the first 40.
    public var root: DiagramNodeID?
    /// Cards opened by hand, which list every column.
    public var expanded: Set<DiagramNodeID>
    /// Cards whose columns were chosen one by one.
    public var columns: [DiagramNodeID: Set<String>]

    public init(
        detail: DiagramDetail = .keys, root: DiagramNodeID? = nil, expanded: Set<DiagramNodeID> = [], columns: [DiagramNodeID: Set<String>] = [:]
    ) {
        self.detail = detail
        self.root = root
        self.expanded = expanded
        self.columns = columns
    }
}

/// The columns a card lists and the size that takes, in points.
struct CardShape: Sendable, Equatable {
    static let headerHeight = 32
    static let headerHeightWithSchema = 40
    static let rowHeight = 22
    /// A card lists this many of a table's first columns, and any later one
    /// that takes part in a key.
    static let columnLimit = 40
    private static let widths = 160...320
    static let margin = 12
    static let symbolWidth = 18
    static let typeGap = 12

    /// Indexes into the table's columns, in the table's order.
    let columns: [Int]
    let hiddenColumnCount: Int
    /// Whether it lists columns only because it was opened by hand.
    let isExpanded: Bool
    let headerHeight: Int
    let width: Int
    let height: Int

    /// - Parameter referenced: names, spelled out, of the columns that a key
    ///   on the diagram refers to. A key may refer to a unique column that is
    ///   not in the primary key, and its line needs a row to end at.
    init(
        table: DiagramTable, content: CardContent, referenced: Set<String>, showsSchema: Bool,
        measuring: some DiagramTextMeasuring
    ) {
        let all = table.columns.indices
        let listsMore = content.detail == .all || content.root == table.id
        let chosen = content.columns[table.id]
        let folded = all.filter { index in
            if let chosen, chosen.contains(table.columns[index].name) { return true }
            // What is planned is to be seen, whatever else the card leaves out.
            if table.columns[index].mark != nil, content.detail != .names || listsMore { return true }
            if chosen != nil || content.detail == .names && !listsMore { return false }
            if listsMore, index < Self.columnLimit { return true }
            return table.columns[index].isInKey(referenced: referenced)
        }
        isExpanded = content.expanded.contains(table.id) && folded.count < all.count
        columns = isExpanded ? Array(all) : folded
        hiddenColumnCount = all.count - columns.count
        headerHeight = showsSchema ? Self.headerHeightWithSchema : Self.headerHeight

        // A card whose columns were not read has one line that says why, and
        // one that leaves columns out has a line that counts them. One that was
        // opened keeps the line, to be folded with.
        let isNamesOnly = content.detail == .names && !listsMore && !isExpanded
        let hasFootnote = !isNamesOnly && (![.loaded, .group].contains(table.state) || hiddenColumnCount > 0 || isExpanded)
        height = headerHeight + Self.rowHeight * (columns.count + (hasFootnote ? 1 : 0))

        var widest = measuring.width(of: table.ref.name, as: .tableName)
        if showsSchema, let schema = table.ref.database {
            widest = max(widest, measuring.width(of: schema, as: .schemaName))
        }
        for index in columns {
            let column = table.columns[index]
            let name = measuring.width(of: column.name, as: column.isPrimaryKey ? .primaryKeyName : .columnName)
            let type = measuring.width(of: column.type + (column.isNullable ? "?" : ""), as: .columnType)
            widest = max(widest, CGFloat(Self.symbolWidth + Self.typeGap) + name + type)
        }
        // Cut to the limits before the conversion, which stops the app on a
        // number that is too large or none: a type can be thousands of
        // characters long, and a font can be broken.
        let text = widest > 0 ? Int(min(widest.rounded(.up), CGFloat(Self.widths.upperBound))) : 0
        let needed = text + 2 * Self.margin
        width = min(max((needed + 7) / 8 * 8, Self.widths.lowerBound), Self.widths.upperBound)
    }

    var headerMiddle: Int { headerHeight / 2 }

    /// How far below the card's top the middle of the row at `position` is.
    func rowMiddle(_ position: Int) -> Int {
        headerHeight + Self.rowHeight * position + Self.rowHeight / 2
    }
}
