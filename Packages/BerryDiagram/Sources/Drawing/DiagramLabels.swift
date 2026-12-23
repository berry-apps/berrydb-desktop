/// The words on a diagram that are not names from the database. The module
/// has no translations; an app with some passes its own.
public struct DiagramLabels: Sendable {
    public var moreColumns: @Sendable (Int) -> String
    public var noRelationships: String
    public var readingColumns: String
    public var noPermission: String
    public var noLongerExists: String

    public init(
        moreColumns: @escaping @Sendable (Int) -> String, noRelationships: String, readingColumns: String,
        noPermission: String, noLongerExists: String
    ) {
        self.moreColumns = moreColumns
        self.noRelationships = noRelationships
        self.readingColumns = readingColumns
        self.noPermission = noPermission
        self.noLongerExists = noLongerExists
    }

    public static let english = DiagramLabels(
        moreColumns: { $0 == 1 ? "1 more column" : "\($0) more columns" }, noRelationships: "No relationships",
        readingColumns: "Reading columns…", noPermission: "No permission to read columns",
        noLongerExists: "No longer exists"
    )
}
