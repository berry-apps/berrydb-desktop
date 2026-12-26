import Foundation

/// Which document of Elasticsearch a write is for, and in which state. A
/// `DataSourceChangeSet` holds it as the id: the text of the `_id` where that
/// says it all, else an object with the names that a hit has for the parts.
public struct ElasticsearchDocumentID: Equatable, Sendable {
    /// Every write of a document gives it another one
    /// (https://www.elastic.co/guide/en/elasticsearch/reference/current/optimistic-concurrency-control.html).
    public struct Version: Equatable, Sendable {
        public let sequenceNumber: Int64
        public let primaryTerm: Int64

        public init(sequenceNumber: Int64, primaryTerm: Int64) {
            self.sequenceNumber = sequenceNumber
            self.primaryTerm = primaryTerm
        }
    }

    /// What the server checks as part of the write.
    public enum Condition: Equatable, Sendable {
        case none
        /// No document has the `_id` yet.
        case isNew
        /// The document still has this version. Nil stands for the one that is
        /// read right before the write, which a review cannot know.
        case version(Version?)
    }

    public var id: String
    /// The index that holds the document, where it was found through another
    /// name, such as an alias.
    public var index: String?
    /// What the document was saved with to choose its shard. The server looks
    /// on another shard without it.
    public var routing: String?
    public var condition: Condition

    public init(id: String, index: String? = nil, routing: String? = nil, condition: Condition = .none) {
        self.id = id
        self.index = index
        self.routing = routing
        self.condition = condition
    }

    /// From the id of a change set, or from a hit. Nil without an `_id`.
    public init?(_ value: BerryDocument) {
        if case .string(let id) = value, !id.isEmpty {
            self.init(id: id)
            return
        }
        guard case .string(let id)? = value["_id"], !id.isEmpty else { return nil }
        func text(_ name: String) -> String? {
            if case .string(let text)? = value[name] { text } else { nil }
        }
        var condition = Condition.none
        if value["op_type"] == .string("create") {
            condition = .isNew
        } else if case .int(let number)? = value["_seq_no"], case .int(let term)? = value["_primary_term"] {
            condition = .version(Version(sequenceNumber: number, primaryTerm: term))
        } else if value["_seq_no"] != nil {
            condition = .version(nil)
        }
        self.init(id: id, index: text("_index"), routing: text("_routing"), condition: condition)
    }

    /// The id for a change set.
    public var document: BerryDocument {
        var parts: [(String, BerryDocument)] = [("_id", .string(id))]
        if let index { parts.append(("_index", .string(index))) }
        if let routing { parts.append(("_routing", .string(routing))) }
        switch condition {
        case .none: break
        case .isNew: parts.append(("op_type", .string("create")))
        case .version(let version):
            let number: BerryDocument? = version.map { BerryDocument.int($0.sequenceNumber) }
            let term: BerryDocument? = version.map { BerryDocument.int($0.primaryTerm) }
            parts.append(("_seq_no", number ?? .null))
            parts.append(("_primary_term", term ?? .null))
        }
        return parts.count == 1 ? .string(id) : .object(parts)
    }

    /// The parameters of the request. A version that is not known yet is
    /// shown as an ellipsis.
    public var parameters: [(name: String, value: String)] {
        var parameters: [(name: String, value: String)] = []
        if let routing { parameters.append((name: "routing", value: routing)) }
        switch condition {
        case .none: break
        case .isNew: parameters.append((name: "op_type", value: "create"))
        case .version(let version):
            let number = version.map { String($0.sequenceNumber) } ?? "…"
            let term = version.map { String($0.primaryTerm) } ?? "…"
            parameters.append((name: "if_seq_no", value: number))
            parameters.append((name: "if_primary_term", value: term))
        }
        return parameters
    }

    /// A document that was read by its id, without the version it had: that
    /// is no part of what a person sees or edits.
    public static func withoutVersion(_ document: BerryDocument) -> BerryDocument {
        guard case .object(let parts) = document else { return document }
        return .object(parts.filter { $0.0 != "_seq_no" && $0.0 != "_primary_term" })
    }
}
