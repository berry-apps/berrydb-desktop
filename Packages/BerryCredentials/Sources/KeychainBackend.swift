import BerryAppGroup
import Foundation
import os
import Security
import Synchronization

/// A generic password item: every BerryDB secret is one.
public struct KeychainItem: Hashable, Codable, Sendable {
    public let service: String
    /// Nil for the connection secrets, which are matched by service alone.
    public let account: String?

    public init(service: String, account: String? = nil) {
        self.service = service
        self.account = account
    }

    /// The sign-in token of the license.
    public static let licenseToken = KeychainItem(service: "dev.berrydb.license", account: "api_token")

    /// Whether the app makes the content itself and trusts it as its own: a
    /// key, or the mark that the secrets were moved. An entitled build keeps
    /// these in the data protection keychain only.
    var isOwnKey: Bool { Self.ownKeys.contains(service) }

    private static let ownKeys: Set<String> = [
        MCPAccessKeyStore.service, MCPAccessKeyStore.connectionsService, MCPAuditKeyStore.service,
        MigratingKeychain.moveMark.service,
    ]
}

public enum KeychainBackendError: Error, Equatable {
    /// `errSecMissingEntitlement`: the process may not use the data
    /// protection keychain, or not with the access group asked for.
    case missingEntitlement
    case unexpectedStatus(OSStatus)

    init(status: OSStatus) {
        self = status == errSecMissingEntitlement ? .missingEntitlement : .unexpectedStatus(status)
    }

    /// The Security framework status this error stands for.
    public var status: OSStatus {
        switch self {
        case .missingEntitlement: errSecMissingEntitlement
        case .unexpectedStatus(let status): status
        }
    }
}

/// One keychain implementation. `read` returns nil only when no item is
/// stored and throws for any other failure, so a caller never takes a
/// refusal for "nothing stored yet".
public protocol KeychainBackend: Sendable {
    func read(_ item: KeychainItem) throws -> Data?
    func write(_ data: Data, to item: KeychainItem) throws
    func delete(_ item: KeychainItem) throws
}

/// The file-based login keychain every earlier version stored its secrets
/// in. The queries are the ones those versions used, so the items they wrote
/// are found and updated in place.
public struct LegacyKeychain: KeychainBackend {
    public init() {}

    public func read(_ item: KeychainItem) throws -> Data? {
        try SecItemQueries.read(SecItemQueries.base(item))
    }

    public func write(_ data: Data, to item: KeychainItem) throws {
        try SecItemQueries.write(data, base: SecItemQueries.base(item))
    }

    public func delete(_ item: KeychainItem) throws {
        try SecItemQueries.delete(SecItemQueries.base(item))
    }
}

/// The data protection keychain, the one iOS uses, in the access group the
/// app and its helpers are to share. Items there are shared through
/// `keychain-access-groups` rather than per-item access control lists, so a
/// helper signed by the same team reads them without a prompt
/// (https://developer.apple.com/documentation/security/ksecusedataprotectionkeychain,
/// https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains).
///
/// A process signed without that entitlement gets `errSecMissingEntitlement`.
/// Observed on macOS 27.2 with an unsigned binary and with a Developer ID
/// signed one carrying only the application-groups entitlement: with the
/// access group set, read, add and delete all fail with it. Without the
/// access group, a read answers `errSecItemNotFound` instead and only the
/// add fails, which is why the group is always passed.
public struct DataProtectionKeychain: KeychainBackend {
    public let accessGroup: String

    public init(accessGroup: String) {
        self.accessGroup = accessGroup
    }

    private func base(_ item: KeychainItem) -> [String: Any] {
        var query = SecItemQueries.base(item)
        query[kSecUseDataProtectionKeychain as String] = true
        query[kSecAttrAccessGroup as String] = accessGroup
        return query
    }

    public func read(_ item: KeychainItem) throws -> Data? {
        try SecItemQueries.read(base(item))
    }

    public func write(_ data: Data, to item: KeychainItem) throws {
        try SecItemQueries.write(data, base: base(item))
    }

    public func delete(_ item: KeychainItem) throws {
        try SecItemQueries.delete(base(item))
    }
}

/// Keeps secrets in the data protection keychain and moves those of earlier
/// versions there from the legacy keychain, once.
///
/// Whether the data protection keychain is used at all is decided once, from
/// the process's own `keychain-access-groups` entitlement. A build signed
/// without it, an unsigned or test build included, uses the legacy keychain
/// only and never queries the data protection keychain, so it stores and
/// reads every secret exactly as earlier versions did.
///
/// With the entitlement, `moveOnce` copies the saved secrets and then stores
/// a mark in the data protection keychain. From then on the legacy keychain
/// is read only for the items the mark names, which could not be read or
/// copied, and for these only when they are used: macOS can ask about each
/// one, and nobody should be asked at every start. Before the mark, a read
/// that finds nothing in the data protection keychain copies the legacy item.
/// The keys the app makes itself (`KeychainItem.isOwnKey`) are kept in the
/// data protection keychain only.
///
/// The move never deletes the legacy item: a failed copy after such a delete
/// would lose the secret. The next write or delete removes the legacy copy.
///
/// A legacy read can wait for the person to answer macOS, so nothing is
/// locked meanwhile. Each write and delete counts as a change of its item,
/// and a copy is stored only when the item did not change since the read
/// began: it neither replaces a newer value nor brings a deleted one back.
///
/// Writes and deletes remove the legacy item first: a legacy query
/// carries no data protection attribute, yet in a sandboxed process with the
/// entitlement macOS was observed (macOS 27.2, system log of a TestFlight
/// build) to route a legacy `SecItemDelete` to the data protection keychain,
/// where it removed the item written a moment earlier. Deleting first is
/// correct whichever keychain a legacy call reaches. The caller holds the
/// value, so a failed data protection write loses nothing it does not have,
/// and the write throws so the caller can report it.
///
/// An entitled process should never get `errSecMissingEntitlement`. If it
/// does, it is logged: a read falls back to the legacy item, except for the
/// app's own keys and once the mark was read, and a write fails rather than
/// putting a new secret where it would not be looked for. Nothing is
/// remembered, so the next call asks the data protection keychain again.
public final class MigratingKeychain: KeychainBackend {
    /// The access group the app and its helpers are to share, written like
    /// the application group, with the team identifier in front.
    public static let accessGroup = AppGroup.identifier

    public static let standard = MigratingKeychain(
        dataProtection: DataProtectionKeychain(accessGroup: accessGroup), legacy: LegacyKeychain(),
        hasAccessGroupEntitlement: processHasAccessGroupEntitlement(accessGroup)
    )

    private static let log = Logger(subsystem: "dev.berrydb", category: "keychain")

    private let dataProtection: any KeychainBackend
    private let legacy: any KeychainBackend
    private let usesDataProtection: Bool

    /// The items a finished move left behind.
    private struct Mark: Codable, Sendable {
        var left: [KeychainItem]
    }

    static let moveMark = KeychainItem(service: "dev.berrydb.keychain-move", account: "berrydb")

    private struct State: Sendable {
        /// How often each item was written or deleted by this process.
        var changes: [KeychainItem: Int] = [:]
        /// The stored mark, once it was found.
        var mark: Mark?
    }

    private let state = Mutex(State())

    public init(dataProtection: any KeychainBackend, legacy: any KeychainBackend, hasAccessGroupEntitlement: Bool) {
        self.dataProtection = dataProtection
        self.legacy = legacy
        usesDataProtection = hasAccessGroupEntitlement
    }

    /// Whether the running process is signed with `group` in its
    /// `keychain-access-groups` entitlement, read with
    /// `SecTaskCopyValueForEntitlement`
    /// (https://developer.apple.com/documentation/security/sectaskcopyvalueforentitlement(_:_:_:)),
    /// the same way `AppGroup` checks the application-groups entitlement.
    static func processHasAccessGroupEntitlement(_ group: String) -> Bool {
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, "keychain-access-groups" as CFString, nil),
              let groups = value as? [String]
        else { return false }
        return groups.contains(group)
    }

    private static func logMissingEntitlement(_ operation: String, _ item: KeychainItem) {
        log.error("Data protection keychain refused \(operation, privacy: .public) of \(item.service, privacy: .private) with errSecMissingEntitlement despite the keychain access group entitlement")
    }

    private static func logFailure(_ operation: String, _ item: KeychainItem, _ error: Error) {
        let status = (error as? KeychainBackendError)?.status
        if let status {
            log.error("Keychain \(operation, privacy: .public) of \(item.service, privacy: .private) failed, status \(status, privacy: .public)")
        } else {
            log.error("Keychain \(operation, privacy: .public) of \(item.service, privacy: .private) failed with a non-keychain error")
        }
    }

    public func read(_ item: KeychainItem) throws -> Data? {
        guard usesDataProtection else { return try legacy.read(item) }
        let (changes, mark) = state.withLock { ($0.changes[item] ?? 0, $0.mark) }
        do {
            if let found = try dataProtection.read(item) { return found }
        } catch KeychainBackendError.missingEntitlement where mark == nil && !item.isOwnKey {
            Self.logMissingEntitlement("a read", item)
            return try legacy.read(item)
        }
        guard try mayReadLegacy(item) else { return nil }
        return try copyLegacy(item, unchangedSince: changes)
    }

    private func copyLegacy(_ item: KeychainItem, unchangedSince changes: Int) throws -> Data? {
        guard let value = try legacy.read(item) else { return nil }
        return try keep(value, of: item, unchangedSince: changes)
    }

    /// Stores what the legacy keychain held for `item`, and returns what
    /// counts now: that value, or what was stored or deleted meanwhile.
    private func keep(_ value: Data, of item: KeychainItem, unchangedSince changes: Int) throws -> Data? {
        try state.withLock { state throws -> Data? in
            let stored = try dataProtection.read(item)
            let isChanged = (state.changes[item] ?? 0) != changes
            if stored != nil || isChanged { return stored }
            do {
                try dataProtection.write(value, to: item)
            } catch {
                Self.logFailure("move to the data protection keychain", item, error)
            }
            return value
        }
    }

    private func mayReadLegacy(_ item: KeychainItem) throws -> Bool {
        guard !item.isOwnKey else { return false }
        guard let mark = try storedMark() else { return true }
        return mark.left.contains(item)
    }

    private func storedMark() throws -> Mark? {
        if let known = state.withLock({ $0.mark }) { return known }
        guard let data = try dataProtection.read(Self.moveMark) else { return nil }
        let mark = (try? JSONDecoder().decode(Mark.self, from: data)) ?? Mark(left: [])
        state.withLock { $0.mark = mark }
        return mark
    }

    /// Copies `items` from the legacy keychain, where the data protection
    /// keychain has none, and marks the move as done, after which a later
    /// call does nothing. Can wait for macOS, so it is called off the main
    /// thread.
    public func moveOnce(_ items: [KeychainItem]) {
        guard usesDataProtection else { return }
        do {
            guard try storedMark() == nil else { return }
            let done = Mark(left: items.filter { !$0.isOwnKey && !isMoved($0) })
            try dataProtection.write(try JSONEncoder().encode(done), to: Self.moveMark)
            state.withLock { $0.mark = done }
        } catch {
            // Without a mark the next start moves again.
            Self.logFailure("move of the saved secrets", Self.moveMark, error)
        }
    }

    /// Has `moveOnce` move again, for connections that come from the data of
    /// an earlier version after the first move.
    public func forgetMove() {
        guard usesDataProtection else { return }
        do {
            try dataProtection.delete(Self.moveMark)
            state.withLock { $0.mark = nil }
        } catch {
            Self.logFailure("delete of the mark", Self.moveMark, error)
        }
    }

    /// Also true for an item that neither keychain has. Called while there is
    /// no mark, so it does not look for one at each item.
    private func isMoved(_ item: KeychainItem) -> Bool {
        do {
            let changes = state.withLock { $0.changes[item] ?? 0 }
            if try dataProtection.read(item) != nil { return true }
            guard try copyLegacy(item, unchangedSince: changes) != nil else { return true }
            return try dataProtection.read(item) != nil
        } catch {
            Self.logFailure("move to the data protection keychain", item, error)
            return false
        }
    }

    public func write(_ data: Data, to item: KeychainItem) throws {
        guard usesDataProtection else { return try legacy.write(data, to: item) }
        // The legacy copy goes first because a legacy delete may reach the
        // data protection keychain; see the type documentation. The caller
        // holds `data`, so a failure below loses nothing it does not have.
        do {
            try legacy.delete(item)
        } catch {
            Self.logFailure("legacy delete before a write", item, error)
        }
        do {
            try state.withLock { state in
                state.changes[item, default: 0] += 1
                try dataProtection.write(data, to: item)
            }
        } catch KeychainBackendError.missingEntitlement {
            Self.logMissingEntitlement("a write", item)
            throw KeychainBackendError.missingEntitlement
        } catch {
            Self.logFailure("write to the data protection keychain", item, error)
            throw error
        }
    }

    public func delete(_ item: KeychainItem) throws {
        guard usesDataProtection else { return try legacy.delete(item) }
        var failure: Error?
        do {
            try legacy.delete(item)
        } catch {
            Self.logFailure("legacy delete", item, error)
            // A copy that is never read again is no reason to refuse.
            if (try? mayReadLegacy(item)) ?? true { failure = error }
        }
        do {
            try state.withLock { state in
                state.changes[item, default: 0] += 1
                try dataProtection.delete(item)
            }
        } catch {
            failure = error
        }
        if let failure { throw failure }
    }
}

/// The `SecItem` calls both keychains share; they differ only in the
/// attributes of the base query.
private enum SecItemQueries {
    static func base(_ item: KeychainItem) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: item.service,
        ]
        if let account = item.account { query[kSecAttrAccount as String] = account }
        return query
    }

    static func read(_ base: [String: Any]) throws -> Data? {
        var query = base
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data else { throw KeychainBackendError.unexpectedStatus(status) }
            return data
        case errSecItemNotFound:
            return nil
        default:
            throw KeychainBackendError(status: status)
        }
    }

    static func write(_ data: Data, base: [String: Any]) throws {
        let status = SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw KeychainBackendError(status: status) }
        var add = base
        add[kSecValueData as String] = data
        // Accessible after first unlock: reconnect-on-wake works without
        // prompting, but secrets stay protected before first unlock.
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        guard addStatus == errSecSuccess else { throw KeychainBackendError(status: addStatus) }
    }

    static func delete(_ base: [String: Any]) throws {
        let status = SecItemDelete(base as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainBackendError(status: status)
        }
    }
}
