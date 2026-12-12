import BerryAppGroup
import Foundation
import Security
import Synchronization

/// A generic password item: every BerryDB secret is one.
public struct KeychainItem: Hashable, Sendable {
    public let service: String
    /// Nil for the connection secrets, which are matched by service alone.
    public let account: String?

    public init(service: String, account: String? = nil) {
        self.service = service
        self.account = account
    }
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

/// Moves secrets from the legacy keychain into the data protection keychain
/// as they are used.
///
/// A read prefers the data protection item. When there is none, the legacy
/// item is read, copied across and then deleted; it is deleted only once the
/// copy is stored, so a failure leaves the secret where it was. Writes go to
/// the data protection keychain and drop any legacy copy; deletes remove
/// both.
///
/// A build without a keychain access group entitlement cannot use the data
/// protection keychain at all. The first `errSecMissingEntitlement` switches
/// this instance to the legacy keychain alone for the rest of the process, so
/// such a build stores and reads every secret exactly as earlier versions
/// did, at the cost of one extra keychain call.
public final class MigratingKeychain: KeychainBackend {
    /// The access group the app and its helpers are to share, written like
    /// the application group, with the team identifier in front.
    public static let accessGroup = AppGroup.identifier

    public static let standard = MigratingKeychain(
        dataProtection: DataProtectionKeychain(accessGroup: accessGroup), legacy: LegacyKeychain()
    )

    private let dataProtection: any KeychainBackend
    private let legacy: any KeychainBackend
    private let legacyOnly = Mutex(false)

    public init(dataProtection: any KeychainBackend, legacy: any KeychainBackend) {
        self.dataProtection = dataProtection
        self.legacy = legacy
    }

    private var usesLegacyOnly: Bool { legacyOnly.withLock { $0 } }

    /// Runs `body` against the data protection keychain. Returns false, and
    /// remembers it, when the process is not entitled to that keychain.
    private func onDataProtection(_ body: (any KeychainBackend) throws -> Void) throws -> Bool {
        guard !usesLegacyOnly else { return false }
        do {
            try body(dataProtection)
            return true
        } catch KeychainBackendError.missingEntitlement {
            legacyOnly.withLock { $0 = true }
            return false
        }
    }

    public func read(_ item: KeychainItem) throws -> Data? {
        var found: Data?
        guard try onDataProtection({ found = try $0.read(item) }) else { return try legacy.read(item) }
        if let found { return found }

        guard let value = try legacy.read(item) else { return nil }
        // The value is returned whether or not the move succeeds; a failed
        // move is tried again on the next read.
        if (try? onDataProtection({ try $0.write(value, to: item) })) == true {
            try? legacy.delete(item)
        }
        return value
    }

    public func write(_ data: Data, to item: KeychainItem) throws {
        if try onDataProtection({ try $0.write(data, to: item) }) {
            try? legacy.delete(item)
        } else {
            try legacy.write(data, to: item)
        }
    }

    public func delete(_ item: KeychainItem) throws {
        var failure: Error?
        do {
            _ = try onDataProtection { try $0.delete(item) }
        } catch {
            failure = error
        }
        try legacy.delete(item)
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
