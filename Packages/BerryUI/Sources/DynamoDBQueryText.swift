import BerryDriverKit
import Foundation

/// The texts of the DynamoDB tab that are put together. Each takes a bundle,
/// so that tests can read them in every language.
enum DynamoDBQueryText {
    // MARK: Cost

    /// A page of a Scan or Query reads at most 1 MB
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/Scan.html#Scan.Pagination).
    private static let pageBytes = 1024 * 1024
    /// What one unit reads with strong consistency; without it, two of them
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/read-write-operations.html).
    private static let unitBytes = 4096

    static func units(forReading bytes: Int64, isConsistent: Bool) -> Int64 {
        let (full, rest) = bytes.quotientAndRemainder(dividingBy: Int64(unitBytes))
        let whole = rest > 0 ? full + 1 : full
        return isConsistent ? whole : (whole + 1) / 2
    }

    /// The most units one page of `limit` items can take.
    static func mostUnits(limit: Int?, isConsistent: Bool) -> Int64 {
        var bytes = pageBytes
        if let limit, limit < pageBytes / DynamoDBItem.maximumBytes + 1 { bytes = max(limit, 1) * DynamoDBItem.maximumBytes }
        return units(forReading: Int64(min(bytes, pageBytes)), isConsistent: isConsistent)
    }

    /// What is said before a Scan starts, each on a line of its own.
    static func scanNotes(
        _ request: DynamoDBItemRequest, size: DynamoDBTableDetails.Size?, bundle: Bundle = berryModuleBundle
    ) -> [String] {
        var notes = [String(
            localized: "A Scan reads one item after another. Every item it reads is billed, also those the filters leave out.",
            bundle: bundle
        )]
        if let size {
            let items = size.itemCount.formatted()
            let bytes = ByteCountFormatter.string(fromByteCount: size.bytes, countStyle: .binary)
            let all = units(forReading: size.bytes, isConsistent: request.isConsistentRead).formatted()
            notes.append(String(
                localized: "\(request.index ?? request.table) has about \(items) items (\(bytes)). Reading all of it takes about \(all) read capacity units.",
                bundle: bundle
            ))
        }
        let most = mostUnits(limit: request.limit, isConsistent: request.isConsistentRead).formatted()
        if let limit = request.limit {
            notes.append(String(
                localized: "This page reads at most \(limit.formatted()) items or 1 MB, which is up to \(most) units. The next page is read only when asked for.",
                bundle: bundle
            ))
        } else {
            notes.append(String(
                localized: "The request has no Limit. This page reads at most 1 MB, which is up to \(most) units. The next page is read only when asked for.",
                bundle: bundle
            ))
        }
        return notes
    }

    // MARK: Status

    /// "25 items · 400 read · 12.5 capacity units"
    static func totals(_ totals: DynamoDBQueryTabState.Totals, bundle: Bundle = berryModuleBundle) -> String {
        var parts = [String(localized: "\(totals.items.formatted()) items", bundle: bundle)]
        if let read = totals.read { parts.append(String(localized: "\(read.formatted()) read", bundle: bundle)) }
        if let units = totals.units {
            let shown = units.formatted(.number.precision(.fractionLength(0...1)))
            parts.append(String(localized: "\(shown) capacity units", bundle: bundle))
        }
        return parts.joined(separator: " · ")
    }

    static func outcome(_ outcome: DynamoDBQueryTabState.Outcome, bundle: Bundle = berryModuleBundle) -> String {
        switch outcome {
        case .stopped: String(localized: "Stopped. What was read before the stop can still be billed.", bundle: bundle)
        case .notSent: String(localized: "Stopped. Nothing was sent.", bundle: bundle)
        case .notApproved: String(localized: "Not approved. Nothing was sent.", bundle: bundle)
        case .written(.deleteItem): String(localized: "The item was deleted.", bundle: bundle)
        case .written(.putItem): String(localized: "The item was written. Run the query again to see it in its place.", bundle: bundle)
        case .written: String(localized: "The item was written.", bundle: bundle)
        }
    }

    static func itemSize(_ bytes: Int, bundle: Bundle = berryModuleBundle) -> String {
        let shown = (Double(bytes) / 1024).formatted(.number.precision(.fractionLength(0...1)))
        return String(localized: "About \(shown) of 400 KB", bundle: bundle)
    }

    // MARK: Problems

    static func problem(_ problem: DynamoDBReadForm.Problem, bundle: Bundle = berryModuleBundle) -> String {
        switch problem {
        case .noTable: String(localized: "Choose a table.", bundle: bundle)
        case .keysUnknown:
            String(localized: "The keys of the table are not known, so no Query can be made here. It can be written as JSON.", bundle: bundle)
        case .noKeyValue(let name): String(localized: "Enter a value for the key “\(name)”.", bundle: bundle)
        case .noAttribute: String(localized: "Enter the name of an attribute in each filter.", bundle: bundle)
        case .notOfType(let name, let type):
            String(localized: "The value for “\(name)” is not of the type \(typeName(type, bundle: bundle)).", bundle: bundle)
        case .noIndex(let name): String(localized: "The table has no index “\(name)”.", bundle: bundle)
        case .limit: String(localized: "The page size must be 1 or more.", bundle: bundle)
        case .request(let problem): Self.problem(problem, bundle: bundle)
        }
    }

    static func problem(_ problem: DynamoDBRequestProblem, bundle: Bundle = berryModuleBundle) -> String {
        switch problem {
        case .notJSON(let reason): String(localized: "This is not valid JSON: \(reason)", bundle: bundle)
        case .noOperation: String(localized: "“Operation” is missing. It names what to do, such as \"Query\".", bundle: bundle)
        case .unknownOperation(let name):
            String(
                localized: "“\(name)” cannot be sent from here. The operations are \(DynamoDBOperation.allCases.map(\.rawValue).joined(separator: ", ")).",
                bundle: bundle
            )
        case .noTable: String(localized: "“TableName” is missing.", bundle: bundle)
        case .badValue(let part, "", let reason): "\(part): \(reason)"
        case .badValue(let part, let attribute, let reason): "\(part), “\(attribute)”: \(reason)"
        case .emptySet(let attribute): String(localized: "“\(attribute)” holds an empty set, which DynamoDB does not store.", bundle: bundle)
        }
    }

    static func problem(_ problem: DynamoDBItemEditor.Problem, bundle: Bundle = berryModuleBundle) -> String {
        switch problem {
        case .text(let problem): Self.problem(problem, bundle: bundle)
        case .change(.keyChanged(let name)):
            String(localized: "“\(name)” is part of the key, which cannot be changed. Create a new item instead.", bundle: bundle)
        case .change(.noKey(let name)): String(localized: "The key attribute “\(name)” is missing.", bundle: bundle)
        case .change(.keyType(let name, let expected)):
            String(localized: "The key attribute “\(name)” must have the type \(expected.rawValue).", bundle: bundle)
        case .change(.tooManyAttributes(let count)):
            String(
                localized: "This compares \(count.formatted()) attributes, more than one condition can hold. Nothing was sent, because the write could replace a newer value. As JSON, a request can be sent with a condition of its own.",
                bundle: bundle
            )
        case .change(.request(let problem)): Self.problem(problem, bundle: bundle)
        case .unchanged: String(localized: "Nothing was changed.", bundle: bundle)
        case .gone: String(localized: "The item no longer exists.", bundle: bundle)
        case .conflict:
            String(
                localized: "Nothing was written: the item was changed or deleted after it was read here. Read it again to see how it is now.",
                bundle: bundle
            )
        case .keyTaken: String(localized: "Nothing was written: there is an item with this key.", bundle: bundle)
        case .notApproved: outcome(.notApproved, bundle: bundle)
        case .server(let message): message
        }
    }

    // MARK: Fields

    static func typeName(_ type: DynamoDBReadForm.ValueType, bundle: Bundle = berryModuleBundle) -> String {
        switch type {
        case .string: String(localized: "String", bundle: bundle)
        case .number: String(localized: "Number", bundle: bundle)
        case .bool: String(localized: "Boolean", bundle: bundle)
        case .null: "NULL"
        case .binary: String(localized: "Binary (Base64)", bundle: bundle)
        }
    }

    static func name(of comparison: DynamoDBRead.Filter.Comparison, bundle: Bundle = berryModuleBundle) -> String {
        switch comparison {
        case .equal: "="
        case .notEqual: "≠"
        case .less: "<"
        case .lessOrEqual: "≤"
        case .greater: ">"
        case .greaterOrEqual: "≥"
        case .between: String(localized: "between", bundle: bundle)
        case .beginsWith: String(localized: "starts with", bundle: bundle)
        case .contains: String(localized: "contains", bundle: bundle)
        case .exists: String(localized: "exists", bundle: bundle)
        case .notExists: String(localized: "does not exist", bundle: bundle)
        }
    }

    /// "customer, year" for the key of a table or index.
    static func key(_ partition: DynamoDBKeyAttribute, _ sort: DynamoDBKeyAttribute?) -> String {
        [partition.name, sort?.name].compactMap(\.self).joined(separator: ", ")
    }
}
