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
        // Those of a virtual table are the arguments of its module.
        rules.options = options.map { $0.map(masked) }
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

extension GraphReader.ChangeEntry {
    /// The entry with the passwords in the defaults of its columns masked, for
    /// a reader outside the app. A default is stored as the server gives it,
    /// since a masked one would read as a change of its table; the rules were
    /// masked before they were stored.
    public func withoutPasswords() -> Self {
        guard let diff, diff.columnsChanged.contains(where: { $0.from.defaultValue != nil || $0.to.defaultValue != nil }) else {
            return self
        }
        let columns = diff.columnsChanged.map { change in
            SchemaDefinitionDiff.ColumnChange(
                name: change.name, from: change.from.withoutPasswords(), to: change.to.withoutPasswords()
            )
        }
        let masked = SchemaDefinitionDiff(
            columnsAdded: diff.columnsAdded, columnsRemoved: diff.columnsRemoved, columnsChanged: columns,
            columnsReordered: diff.columnsReordered, indexesAdded: diff.indexesAdded,
            indexesRemoved: diff.indexesRemoved, indexesChanged: diff.indexesChanged
        )
        return Self(
            at: at, kind: kind, database: database, name: name, objectKind: objectKind, diff: masked,
            relation: relation, rules: rules
        )
    }
}

extension SchemaDefinition.Column {
    func withoutPasswords() -> Self {
        Self(
            name: name, type: type, nullable: nullable,
            defaultValue: defaultValue.map { SQLSecretRedactor.redact($0, driver: nil) }, primaryKey: primaryKey
        )
    }
}
