/// An introspector of an engine whose enumerated types have names of their own,
/// which do not tell their values.
public protocol EnumeratedTypeListing: Introspector {
    /// The values of each column of `table` that has such a type, by the
    /// column's name and in the order of the type.
    func enumeratedValues(in table: TableRef) async throws -> [String: [String]]
}
