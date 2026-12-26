/// What a search connection takes where the name of an index belongs.
public struct SearchName: Sendable, Hashable {
    public enum Kind: Sendable { case index, alias, dataStream }

    public let name: String
    public let kind: Kind

    public init(name: String, kind: Kind) {
        self.name = name
        self.kind = kind
    }
}

/// A field a search can name, with its path from the document on.
public struct SearchField: Sendable, Hashable {
    public let name: String
    /// Several, joined with commas, where the indexes of a pattern differ.
    public let type: String

    public init(name: String, type: String) {
        self.name = name
        self.type = type
    }
}

/// A connection that lists the names an editor can complete.
public protocol SearchNaming: DataSourceConnection {
    func searchNames() async throws -> [SearchName]
    /// `index` can also be an alias, a data stream or a pattern.
    func fields(of index: String) async throws -> [SearchField]
}
