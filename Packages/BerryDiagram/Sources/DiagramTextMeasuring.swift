import CoreGraphics

/// What a text on a card is, which decides its font.
public enum DiagramTextRole: Sendable, Hashable, CaseIterable {
    case tableName
    case schemaName
    case columnName
    case primaryKeyName
    case columnType
    /// The line below the columns of a card, and the title of the tables
    /// without a relationship.
    case footnote
    case note
    case noteStrong
    case noteEmphasis
    case noteCode
}

/// Measures text for the layout. The app measures with the fonts it draws
/// with; a test with a fixed width per character, so a layout does not
/// depend on the fonts of the Mac it runs on.
public protocol DiagramTextMeasuring: Sendable {
    func width(of text: String, as role: DiagramTextRole) -> CGFloat
}
