import BerryDriverKit

/// Which kind of data a `DriverID` holds.
public enum DatabasePersona: Sendable, Equatable {
    case relational
    case document
    case keyValue
    case vector

    public static func persona(for dialect: DriverID) -> DatabasePersona {
        switch dialect {
        case .postgres, .mysql, .sqlite, .libsql, .sqlserver: .relational
        case .mongodb, .dynamodb, .elasticsearch: .document
        case .redis: .keyValue
        case .qdrant: .vector
        }
    }
}
