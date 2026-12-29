import BerryDriverKit

/// One SELECT of a reading. The values of rows in its condition are
/// parameters, so its text holds none of them.
struct ReadingStatement: Sendable, Equatable {
    /// What the columns of its answer are.
    enum Answer: Sendable, Equatable {
        /// One row: the number of rows, then a number for each measure, then
        /// the key of the last row read when `endsWithKey`
        /// (`ReadingStatements.mark(from:)`).
        case totals([ReadingMeasure], endsWithKey: Bool)
        /// A value of the column and its number of rows. More rows than
        /// `atMost` mean that not all values are there.
        case values(String, atMost: Int)
        /// The key of the last row of a part, or no row when fewer are left.
        case end
        /// One row: the smallest and the largest key.
        case span
        /// Rows of the table as they are.
        case rows
    }

    let sql: String
    let parameters: [SQLParameter]
    let answer: Answer
    /// The same statement with its values as literals of the dialect, for a
    /// connection that takes no parameters.
    var literals: String?

    /// The statement in the form that `connection` takes. Throws
    /// `ValuesNotSendable` when it takes none.
    func form(for connection: any DriverConnection) async throws -> ReadingStatement {
        guard !parameters.isEmpty, let literals, let deciding = connection as? any ValueFormDeciding else { return self }
        switch await deciding.valueForm(literals: literals) {
        case .parameters: return self
        case .literals: return ReadingStatement(sql: literals, parameters: [], answer: answer)
        case .neither(let characterSet): throw ValuesNotSendable(characterSet: characterSet)
        }
    }

    /// `parameters` as `ParameterBinding` and `PlanSteps.binding` take them,
    /// under the names that `sql` has for them on SQL Server.
    var binding: [TypedParameter] {
        parameters.enumerated().map { index, value in
            let type: ParameterType = switch value {
            case .int: .integer
            case .double: .decimal
            default: .text
            }
            return TypedParameter(name: Self.variable(index), type: type, value: value)
        }
    }

    static func variable(_ index: Int) -> String { "@p\(index + 1)" }
}

/// The values of a statement can reach the server in no form, since it reads
/// the text of this connection in `characterSet`.
public struct ValuesNotSendable: Error, Sendable, Equatable {
    public let characterSet: String
}
