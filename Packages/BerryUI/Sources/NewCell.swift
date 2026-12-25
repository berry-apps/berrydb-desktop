import BerryDriverKit
import Foundation

/// A row that is not in the table yet. The number tells it apart from the
/// others while rows come and go.
struct NewRow: Equatable, Sendable {
    let number: Int
    var cells: [NewCell]
}

/// One cell of a row that is not in the table yet. "Leave it to the column's
/// default" and "NULL" are different values to the server, so they are kept
/// apart from the first keystroke to the INSERT.
enum NewCell: Equatable, Sendable {
    /// Not touched: the INSERT leaves the column out.
    case unset
    /// The user chose NULL, which wins over the column's default.
    case explicitNull
    case value(BerryValue)

    /// What the INSERT gives the column; nil leaves the column out.
    var sent: BerryValue? {
        switch self {
        case .unset: nil
        case .explicitNull: .null
        case .value(let value): value
        }
    }

    /// Drawn in an untouched cell. DynamoDB has no column defaults: an item
    /// goes without an attribute that is left out.
    static func unsetText(on driver: DriverID?) -> String {
        driver == .dynamodb ? L("not set") : "DEFAULT"
    }

    /// The menu item that puts a cell back to `unset`.
    static func unsetAction(on driver: DriverID?) -> String {
        driver == .dynamodb ? L("Leave Out") : L("Use DEFAULT")
    }
}
