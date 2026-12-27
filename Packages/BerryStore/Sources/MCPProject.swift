import Foundation
import GRDB

/// Rejections of MCP project settings at the store boundary.
public enum MCPProjectError: Error, Equatable, Sendable {
    /// A workspace root was not an absolute path; nothing is saved or
    /// loaded, since a relative root has no stable meaning across processes.
    case workspaceRootMustBeAbsolute(String)
    /// A live-read expiry beyond the whole seconds since 1970 an `Int` can
    /// hold; it cannot be sealed, so nothing is saved.
    case liveReadUntilOutOfRange
}

/// The settings one MCP project holds for one saved connection profile.
///
/// `liveRead` is the only switch that lets the MCP helper open a connection
/// for this profile; it defaults to off so adding a profile to a project
/// exposes schema and graph metadata only.
public struct MCPProfileAccess: Codable, Equatable, Sendable {
    public let profileID: UUID
    public var liveRead: Bool
    /// Column names redacted from live results; stored lowercased, deduped and sorted.
    public var redactedColumns: [String]

    /// When live read stops being honoured; nil means no expiry. Held in whole
    /// seconds because the sealed payload carries whole seconds, so the stored,
    /// sealed and reported values must agree.
    public var liveReadUntil: Date?
    /// Whether agents get the texts of the stored schema and of its recorded
    /// changes: defaults, comments, checks, exclusion constraints, the
    /// conditions and expressions of indexes, the expressions of generated
    /// columns, the arguments of virtual tables and the queries of views.
    /// They can hold values, so they stay off until a person allows them. The
    /// labels of an ENUM are a part of the type and are given either way.
    public var sharesTexts: Bool

    public init(
        profileID: UUID, liveRead: Bool = false, redactedColumns: [String] = [],
        liveReadUntil: Date? = nil, sharesTexts: Bool = false
    ) {
        self.sharesTexts = sharesTexts
        self.profileID = profileID
        self.liveRead = liveRead
        self.redactedColumns = Self.normalizedColumns(redactedColumns)
        self.liveReadUntil = liveReadUntil.map { Date(timeIntervalSince1970: floor($0.timeIntervalSince1970)) }
    }

    static func normalizedColumns(_ columns: [String]) -> [String] {
        Set(columns.map { $0.lowercased() }).sorted()
    }
}

/// A coding-agent project: the workspace roots that select it and the
/// profiles it exposes. Selection by workspace is a convenience, not an
/// authorization boundary (spec §4); access is decided per profile.
public struct MCPProject: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    public var isEnabled: Bool
    public var workspaceRoots: [String]
    public var profiles: [MCPProfileAccess]
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        isEnabled: Bool = false,
        workspaceRoots: [String] = [],
        profiles: [MCPProfileAccess] = [],
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.workspaceRoots = workspaceRoots
        self.profiles = profiles
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// The helper's view of a project: settings as stored, plus which profiles'
/// live-read switch is proven — by a verified per-row HMAC tag — to have
/// been written by BerryDB. `berrydb.status` reports live access from this,
/// never from `MCPProject.profiles` directly.
public struct MCPVerifiedProject: Equatable, Sendable {
    public let project: MCPProject
    /// Profiles whose tag-verified row has liveRead on, in an enabled, verified project.
    public let liveReadProfileIDs: Set<UUID>
    /// False when the key is missing or the project row's tag does not verify.
    public let projectTagValid: Bool
    /// Profiles whose row claims liveRead but whose tag failed or whose ID is duplicated.
    public let rejectedLiveReadProfileIDs: Set<UUID>
    /// Profiles in `liveReadProfileIDs` whose row was sealed while the
    /// connection carried the production label, or by a build that did not
    /// seal the label at all. The helper applies the production limits to
    /// these whatever label the profile carries now.
    public let productionSealedProfileIDs: Set<UUID>
    /// Profiles whose tag-verified row has liveRead on but whose live-read
    /// expiry has passed, in an enabled, verified project. They are in
    /// neither `liveReadProfileIDs` nor `rejectedLiveReadProfileIDs`: the
    /// row is BerryDB's own and only needs renewing. They are never in
    /// `productionSealedProfileIDs` either, so a caller renewing one of
    /// these rows must not read its production limits from that set.
    public let expiredLiveReadProfileIDs: Set<UUID>
    /// Profiles whose tag-verified row shares the texts of the stored schema,
    /// in an enabled, verified project, whatever their live reads are.
    public let sharedTextProfileIDs: Set<UUID>
    /// The connections of `liveReadProfileIDs` as they were when their tags
    /// were checked. A live read opens these, so it reaches the address that
    /// was checked.
    public let checkedProfiles: [UUID: ConnectionProfile]

    public init(
        project: MCPProject,
        liveReadProfileIDs: Set<UUID>,
        projectTagValid: Bool = true,
        rejectedLiveReadProfileIDs: Set<UUID> = [],
        productionSealedProfileIDs: Set<UUID> = [],
        expiredLiveReadProfileIDs: Set<UUID> = [],
        sharedTextProfileIDs: Set<UUID> = [],
        checkedProfiles: [UUID: ConnectionProfile] = [:]
    ) {
        self.project = project
        self.liveReadProfileIDs = liveReadProfileIDs
        self.projectTagValid = projectTagValid
        self.rejectedLiveReadProfileIDs = rejectedLiveReadProfileIDs
        self.productionSealedProfileIDs = productionSealedProfileIDs
        self.expiredLiveReadProfileIDs = expiredLiveReadProfileIDs
        self.sharedTextProfileIDs = sharedTextProfileIDs
        self.checkedProfiles = checkedProfiles
    }
}

struct MCPProjectRecord: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "mcp_project"
    var id: UUID
    var name: String
    var isEnabled: Bool
    var workspaceRootsJSON: String
    var integrityTag: Data?
    var createdAt: Date
    var updatedAt: Date
}

struct MCPProjectProfileRecord: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "mcp_project_profile"
    var projectID: UUID
    var profileID: UUID
    var liveRead: Bool
    var redactedColumnsJSON: String
    var integrityTag: Data?
    var liveReadUntil: Date?
    var sharesTexts: Bool
}

extension MCPProjectProfileRecord {
    /// Reads the expiry leniently. Any process of the same user can write
    /// anything to that column, and the synthesized decoding throws on a
    /// value no date can be made from (`''`, `'not a date'`), which fails
    /// every fetch of the project's rows, and inside a key rotation fails
    /// it after the new key is already stored. Such a value reads as no
    /// expiry instead: a row sealed with one then no longer matches its
    /// tag and is rejected, and a row sealed without one is unaffected.
    /// NULL and every value a date can be made from read as before.
    init(row: Row) throws {
        self.init(
            projectID: try row.decode(forColumn: "projectID"),
            profileID: try row.decode(forColumn: "profileID"),
            liveRead: try row.decode(forColumn: "liveRead"),
            redactedColumnsJSON: try row.decode(forColumn: "redactedColumnsJSON"),
            integrityTag: try row.decode(forColumn: "integrityTag"),
            liveReadUntil: Date.fromDatabaseValue(row["liveReadUntil"] as DatabaseValue),
            // A value that is no boolean counts as off, for the same reason.
            sharesTexts: Bool.fromDatabaseValue(row["sharesTexts"] as DatabaseValue) ?? false
        )
    }
}

extension MCPProject {
    /// Normalizes roots for persisted display/configuration metadata only.
    /// These paths are never an authorization input.
    static func canonicalWorkspaceRoots(_ roots: [String]) throws -> [String] {
        var canonicalRoots = Set<String>()
        for root in roots {
            guard (root as NSString).isAbsolutePath else {
                throw MCPProjectError.workspaceRootMustBeAbsolute(root)
            }
            canonicalRoots.insert(URL(fileURLWithPath: root).standardizedFileURL.path)
        }
        return canonicalRoots.sorted()
    }
}
