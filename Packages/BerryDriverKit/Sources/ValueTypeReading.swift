/// The type whose values a column holds, where the type `tableDetail` names
/// is one over it (a domain, an alias type) or lacks what it keeps.
public struct ColumnValueType: Sendable, Equatable {
    /// With its length, or its precision and scale.
    public let name: String
    /// The values of an enumerated type in its order, nil for any other.
    public let labels: [String]?

    public init(name: String, labels: [String]? = nil) {
        self.name = name
        self.labels = labels
    }
}

/// An introspector of an engine where the declared type of a column does not
/// always tell its values.
public protocol ValueTypeReading: Introspector {
    /// By the name of the column. One that is left out holds the values of
    /// its declared type.
    func valueTypes(in table: TableRef) async throws -> [String: ColumnValueType]
}
