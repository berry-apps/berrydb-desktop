import Foundation
import GRDB

/// A durable reference to something the AI agent created or ran — a query/
/// editor tab it wrote, or a schema object (table/view/trigger/function) it
/// touched — so a chat bubble can link back to it and the user (or the agent
/// itself) can reopen/inspect it later, even after conversation history is
/// reloaded from disk.
public struct Artifact: Identifiable, Codable, Sendable, Equatable {
    public enum Kind: RawRepresentable, Codable, Sendable, Hashable {
        case editorTab
        case mongoShell
        case qdrantQuery
        case elasticsearchQuery
        case table
        case view
        case trigger
        case function
        case other
        /// A kind this build does not know, written by a newer one that
        /// opened the same store. It keeps the stored text, so saving the
        /// artifact again writes that text back instead of losing the kind.
        /// `init(rawValue:)` never returns it for a kind listed above.
        case unknown(String)

        public init(rawValue: String) {
            switch rawValue {
            case "editorTab": self = .editorTab
            case "mongoShell": self = .mongoShell
            case "qdrantQuery": self = .qdrantQuery
            case "elasticsearchQuery": self = .elasticsearchQuery
            case "table": self = .table
            case "view": self = .view
            case "trigger": self = .trigger
            case "function": self = .function
            case "other": self = .other
            default: self = .unknown(rawValue)
            }
        }

        public var rawValue: String {
            switch self {
            case .editorTab: "editorTab"
            case .mongoShell: "mongoShell"
            case .qdrantQuery: "qdrantQuery"
            case .elasticsearchQuery: "elasticsearchQuery"
            case .table: "table"
            case .view: "view"
            case .trigger: "trigger"
            case .function: "function"
            case .other: "other"
            case .unknown(let raw): raw
            }
        }

        /// False for a kind only a newer build can open or change.
        public var isKnown: Bool {
            if case .unknown = self { return false }
            return true
        }

        /// One string, the form the store's `kind` column and the artifact
        /// links saved with chat messages have always had.
        public init(from decoder: any Decoder) throws {
            self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(rawValue)
        }
    }

    public var id: UUID
    /// Unlike `SavedQuery`, there is no "global" artifact — it always
    /// references something on one specific connection.
    public var profileID: UUID
    public var kind: Kind
    public var title: String
    /// Live-pointer reference for schema-object kinds (table/view/trigger/
    /// function): `SchemaObject.id` (`"<database>.<kind>.<name>"`),
    /// re-resolved against the live catalog at open time rather than a frozen
    /// DDL snapshot. Nil for query/tab kinds, which carry their content via
    /// `ArtifactVersion` instead.
    public var objectRef: String?
    /// The thread/message that produced this artifact, if the AI created it.
    /// Nil for artifacts saved manually by the user.
    public var sourceThreadID: UUID?
    public var sourceMessageID: UUID?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        profileID: UUID,
        kind: Kind,
        title: String,
        objectRef: String? = nil,
        sourceThreadID: UUID? = nil,
        sourceMessageID: UUID? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.profileID = profileID
        self.kind = kind
        self.title = title
        self.objectRef = objectRef
        self.sourceThreadID = sourceThreadID
        self.sourceMessageID = sourceMessageID
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

extension Artifact: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "artifact"
}

/// One run/edit of a query-shaped `Artifact` (`.editorTab`/`.mongoShell`/
/// `.qdrantQuery`) — a new version is appended each time the agent (or the
/// user) reruns it, so the artifact's own identity/link never changes but
/// the full history stays traceable.
public struct ArtifactVersion: Identifiable, Codable, Sendable {
    public var id: UUID
    public var artifactID: UUID
    /// Monotonically increasing per artifact, starting at 1.
    public var versionNumber: Int
    /// The SQL/query text run at this version.
    public var payload: String
    /// Bounded JSON result snapshot (columns/rows/truncated flag), or nil if
    /// this version was saved but never actually run.
    public var resultSnapshotJSON: String?
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        artifactID: UUID,
        versionNumber: Int,
        payload: String,
        resultSnapshotJSON: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.artifactID = artifactID
        self.versionNumber = versionNumber
        self.payload = payload
        self.resultSnapshotJSON = resultSnapshotJSON
        self.createdAt = createdAt
    }

    /// Whether `text` is what was run or written at this version. The
    /// assistant joins the statements it ran without the last semicolon, which
    /// the text of a tab can have.
    package func isOf(_ text: String) -> Bool {
        let ends = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ";"))
        return payload.trimmingCharacters(in: ends) == text.trimmingCharacters(in: ends)
    }
}

extension ArtifactVersion: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "artifact_version"
}
