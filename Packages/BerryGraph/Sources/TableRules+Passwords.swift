import BerryCore
import BerryDriverKit

extension TableRules {
    /// The rules with the passwords in their SQL masked, as in the query
    /// history. The query of a view can hold a connection string, as with
    /// `dblink` or OPENROWSET, and what is stored also reaches the assistant
    /// and MCP clients.
    func withoutPasswords() -> TableRules {
        // The engine is not known here. Without one the text is read in every
        // way an engine could, so nothing is missed.
        func masked(_ text: String) -> String { SQLSecretRedactor.redact(text, driver: nil) }
        var rules = self
        rules.viewText = viewText.map(masked)
        for place in rules.columns.indices {
            rules.columns[place].expression = rules.columns[place].expression.map(masked)
        }
        for place in rules.constraints.indices {
            rules.constraints[place].definition = rules.constraints[place].definition.map(masked)
        }
        for place in rules.indexes.indices {
            rules.indexes[place].filter = rules.indexes[place].filter.map(masked)
            rules.indexes[place].parts = rules.indexes[place].parts.map { part in
                guard part.isExpression == true else { return part }
                return Index.Part(masked(part.text), isExpression: true, options: part.options)
            }
        }
        return rules
    }
}
