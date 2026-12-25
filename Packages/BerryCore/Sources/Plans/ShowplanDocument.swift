import BerryDriverKit
import Foundation

/// The showplan that SQL Server answers, taken apart into its statements and
/// operators. `XMLParser` reports one element after the other, so a deep plan
/// takes no recursion.
///
/// The schema is at
/// http://schemas.microsoft.com/sqlserver/2004/07/showplan/sql2022/showplanxml.xsd.
struct ShowplanDocument {
    struct Statement {
        /// Of the statement and of its plan as a whole.
        var attributes: [PlanAttribute]
        var text: String
        var type: String
        /// Whether a procedure or a function runs it.
        var isNested: Bool
        var suggestedIndexes: [PlanSuggestedIndex] = []

        /// Whether the server says that converting a value can keep it from
        /// searching an index
        /// (https://learn.microsoft.com/en-us/sql/relational-databases/event-classes/plan-affecting-convert-event-class).
        var mayLoseAnIndex: Bool {
            attributes.first { $0.name == "Warnings" }?.values
                .contains { $0.hasPrefix("PlanAffectingConvert, ConvertIssue Seek Plan") } == true
        }
    }

    /// A `RelOp` with the element in it that is named after the operator.
    struct Operator {
        var parent: Int?
        var statement: Int
        var attributes: [String: String]
        var details: [String: String] = [:]
        /// The attributes of every `Object`. An operator that writes names
        /// the table first and then each index it keeps up to date.
        var objects: [[String: String]] = []
        /// Conditions and lists of columns, each under the name of its
        /// element.
        var sections: [PlanAttribute] = []
        var output: [String] = []
        var warnings: [String] = []
        /// What each thread of a statement that ran counted.
        var counters: [[String: String]] = []

        subscript(name: String) -> String? { attributes[name] ?? details[name] }

        /// Servers write a flag as `1` or as `true`.
        func isOn(_ name: String) -> Bool { ["1", "true"].contains(self[name]) }

        func has(_ section: String) -> Bool { sections.contains { $0.name == section } }
    }

    private(set) var statements: [Statement] = []
    /// Every operator before the ones below it.
    private(set) var operators: [Operator] = []

    init(_ plan: RawPlan) throws(PlanReadFailure) {
        guard let text = plan.rows.first?.first?.displayString else { throw .missing(plan.columns.first?.name ?? "") }
        guard text.utf8.count <= OrderedJSON.planSizeLimit else { throw .tooLarge }
        // No server sends one, and it could define a text that grows with
        // every use. Within a value `<` is written `&lt;`.
        guard text.hasPrefix("<ShowPlanXML"), !text.contains("<!DOCTYPE") else { throw .notWellFormed }
        let reader = ShowplanParser()
        let parser = XMLParser(data: Data(text.utf8))
        parser.delegate = reader
        let isWhole = parser.parse()
        if let failure = reader.failure { throw failure }
        guard isWhole else { throw .notWellFormed }
        statements = reader.statements
        operators = reader.operators
    }

    /// `[order]]s]` is `order]s`.
    static func unquoted(_ name: String) -> String {
        guard name.hasPrefix("["), name.hasSuffix("]"), name.count > 1 else { return name }
        return name.dropFirst().dropLast().replacingOccurrences(of: "]]", with: "]")
    }

    /// Without what is off or zero, in an order of its own: `XMLParser` does
    /// not tell the one in the document.
    static func attributes(_ values: [String: String], without names: Set<String> = []) -> [PlanAttribute] {
        values.filter { !names.contains($0.key) && !["0", "false"].contains($0.value) }
            .sorted { $0.key < $1.key }.map { PlanAttribute(name: $0.key, values: [$0.value]) }
    }
}

extension [PlanAttribute] {
    fileprivate mutating func add(_ values: [String], to name: String) {
        if let index = firstIndex(where: { $0.name == name }) {
            self[index].values += values
        } else if !values.isEmpty {
            append(PlanAttribute(name: name, values: values))
        }
    }
}

extension PlanSuggestedIndex {
    fileprivate var text: String {
        let include = included.isEmpty ? "" : " INCLUDE (\(included.joined(separator: ", ")))"
        return "\(table) (\(columns.joined(separator: ", ")))\(include), Impact \(impact)"
    }
}

private final class ShowplanParser: NSObject, XMLParserDelegate {
    private(set) var statements: [ShowplanDocument.Statement] = []
    private(set) var operators: [ShowplanDocument.Operator] = []
    private(set) var failure: PlanReadFailure?

    private var depth = 0
    private var parts = 0
    private var openStatements: [(id: Int, depth: Int)] = []
    private var openOperators: [OpenOperator] = []
    /// Where the warnings about a whole statement began.
    private var warnings: Int?
    private var impact = 0.0
    private var columnUsage: String?

    private struct OpenOperator {
        var id: Int
        var depth: Int
        /// The element of `RelOp` that is being read.
        var element = ""
        var section: ShowplanSection?
    }

    /// The elements of `RelOp` that are the same for every operator.
    private static let common: Set<String> = [
        "OutputList", "Warnings", "MemoryFractions", "RunTimeInformation", "RunTimePartitionSummary", "InternalInfo",
    ]

    private func fail(_ failure: PlanReadFailure, _ parser: XMLParser) {
        self.failure = self.failure ?? failure
        parser.abortParsing()
    }

    func parser(
        _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
        attributes: [String: String]
    ) {
        depth += 1
        parts += 1 + attributes.count
        if parts > OrderedJSON.partLimit || operators.count > PlanReader.stepLimit { return fail(.tooLarge, parser) }
        if Task.isCancelled { return fail(.cancelled, parser) }
        if name == "RelOp" {
            guard let statement = openStatements.last?.id else { return fail(.missing("StmtSimple"), parser) }
            // Each operator of a chain adds one level to the tree.
            guard openOperators.count < OrderedJSON.depthLimit / 2 else { return fail(.tooLarge, parser) }
            openOperators.append(OpenOperator(id: operators.count, depth: depth))
            operators.append(.init(
                parent: openOperators.dropLast().last?.id, statement: statement, attributes: attributes
            ))
        } else if !openOperators.isEmpty {
            startInOperator(name, attributes)
        } else {
            startInStatement(name, attributes)
        }
    }

    private func startInStatement(_ name: String, _ attributes: [String: String]) {
        if name.hasPrefix("Stmt") {
            openStatements.append((statements.count, depth))
            statements.append(.init(
                attributes: ShowplanDocument.attributes(
                    attributes, without: ["StatementText", "StatementType", "StatementId", "StatementCompId"]
                ),
                text: attributes["StatementText"] ?? "", type: attributes["StatementType"] ?? "",
                isNested: openStatements.count > 1
            ))
        } else if let statement = openStatements.last?.id {
            if ["QueryPlan", "QueryTimeStats"].contains(name) { statements[statement].attributes += ShowplanDocument.attributes(attributes) }
            startInSuggestion(name, attributes, statement)
            if name == "Warnings" { warnings = depth }
            if name == "Warnings" || warnings == depth - 1 {
                statements[statement].attributes.add(Self.warnings(name, attributes), to: "Warnings")
            }
        }
    }

    /// `MissingIndexes`, where the columns to search by come before the ones
    /// to include.
    private func startInSuggestion(_ name: String, _ attributes: [String: String], _ statement: Int) {
        let last = statements[statement].suggestedIndexes.count - 1
        switch name {
        case "MissingIndexGroup": impact = attributes["Impact"].flatMap(Double.init) ?? 0
        case "MissingIndex":
            let table = ShowplanDocument.unquoted(attributes["Table"] ?? "")
            statements[statement].suggestedIndexes.append(.init(impact: impact, table: table))
        case "ColumnGroup": columnUsage = attributes["Usage"]
        case "Column" where last >= 0:
            let column = ShowplanDocument.unquoted(attributes["Name"] ?? "")
            if columnUsage == "INCLUDE" {
                statements[statement].suggestedIndexes[last].included.append(column)
            } else {
                statements[statement].suggestedIndexes[last].columns.append(column)
            }
        default: break
        }
    }

    private func startInOperator(_ name: String, _ attributes: [String: String]) {
        let top = openOperators.count - 1, id = openOperators[top].id
        let element = openOperators[top].element
        switch depth - openOperators[top].depth {
        case 1:
            openOperators[top].element = name
            if name == "Warnings" { operators[id].warnings += Self.warnings(name, attributes) }
            if !Self.common.contains(name) { operators[id].details = attributes }
        case 2 where element == "OutputList":
            operators[id].output.append(ShowplanSection.column(attributes))
        case 2 where element == "Warnings":
            operators[id].warnings += Self.warnings(name, attributes)
        case 2 where name == "RunTimeCountersPerThread": operators[id].counters.append(attributes)
        case 2 where Self.common.contains(element) || name == "DefinedValues": break
        case 2 where name == "Object": operators[id].objects.append(attributes.mapValues(ShowplanDocument.unquoted))
        case 2: openOperators[top].section = ShowplanSection(name)
        default: openOperators[top].section?.start(name, attributes, depth)
        }
    }

    /// `NoJoinPredicate` is a flag of the element, the others are elements in
    /// it with what they are about.
    private static func warnings(_ name: String, _ attributes: [String: String]) -> [String] {
        let words = ShowplanDocument.attributes(attributes)
        if name == "Warnings" { return words.map(\.name) }
        return [([name] + words.map { "\($0.name) \($0.values[0])" }).joined(separator: ", ")]
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        defer { depth -= 1 }
        if warnings == depth { warnings = nil }
        if let open = openStatements.last, open.depth == depth {
            openStatements.removeLast()
            statements[open.id].attributes.add(statements[open.id].suggestedIndexes.map(\.text), to: "MissingIndexes")
        }
        guard var open = openOperators.popLast(), open.depth != depth else { return }
        if depth - open.depth == 2, let section = open.section {
            operators[open.id].sections.add(section.finished, to: section.name)
            open.section = nil
        } else {
            open.section?.end(name, depth)
        }
        openOperators.append(open)
    }
}

/// One condition or list of columns of an operator, as text.
private struct ShowplanSection {
    let name: String
    private var values: [String] = []
    /// The parts of a condition on an index, all of which a row has to meet.
    private var terms: [String] = []
    private var range: (sign: String, columns: [String], limits: [String])?
    /// Where an expression began. The server gives it as text, and the
    /// elements in it say the same again.
    private var expression: Int?
    private var isDescending = false
    private var isNotNull = false

    init(_ name: String) { self.name = name.hasPrefix("SeekPredicate") ? "SeekPredicates" : name }

    static func column(_ attributes: [String: String]) -> String {
        [attributes["Alias"] ?? attributes["Table"], attributes["Column"]].compactMap(\.self)
            .map(ShowplanDocument.unquoted).joined(separator: ".")
    }

    /// `ScanType` of the schema.
    private static let signs = ["EQ": "=", "LT": "<", "LE": "<=", "GT": ">", "GE": ">=", "NE": "<>"]

    mutating func start(_ element: String, _ attributes: [String: String], _ depth: Int) {
        guard expression == nil else { return }
        switch element {
        case "ScalarOperator":
            expression = depth
            guard let text = attributes["ScalarString"] else { return }
            if range == nil { values.append(text) } else { range?.limits.append(text) }
        case "ColumnReference":
            let column = Self.column(attributes)
            if range != nil {
                range?.columns.append(column)
            } else if isNotNull {
                terms.append(column + " IS NOT NULL")
            } else {
                values.append(column + (isDescending ? " DESC" : ""))
            }
        case "OrderByColumn": isDescending = ["0", "false"].contains(attributes["Ascending"])
        case "Prefix", "StartRange", "EndRange":
            let type = attributes["ScanType"] ?? ""
            range = (Self.signs[type] ?? type, [], [])
        case "IsNotNull": isNotNull = true
        default: break
        }
    }

    mutating func end(_ element: String, _ depth: Int) {
        if let expression {
            if expression == depth { self.expression = nil }
            return
        }
        switch element {
        case "Prefix", "StartRange", "EndRange":
            if let range { terms += zip(range.columns, range.limits).map { "\($0) \(range.sign) \($1)" } }
            range = nil
        case "IsNotNull": isNotNull = false
        case "SeekKeys": endTerms()
        default: break
        }
    }

    private mutating func endTerms() {
        if !terms.isEmpty { values.append(terms.joined(separator: " AND ")) }
        terms = []
    }

    var finished: [String] {
        var section = self
        section.endTerms()
        return section.values
    }
}
