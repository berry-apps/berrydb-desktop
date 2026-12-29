import BerryDriverKit
import CryptoKit
import Foundation
import GRDB

/// What the seals of a saved connection cover. The tags are those of
/// `MCPAccessIntegrity`, under a key of their own and with other domains, so
/// that none counts as another. The address and the protection are sealed
/// apart: a changed address keeps the saved passwords back, a changed
/// protection makes the connection strict. The name counts as protection,
/// because every question before a write tells connections apart by it.
private enum ConnectionIntegrity {
    /// Where the connection leads and which files it opens. The bookmarks
    /// decide which file a path stands for, and the ID of a jump host which
    /// saved password it gets.
    private struct Address: Encodable {
        let domain = "berrydb.connection.address.v1"
        let profileID: String
        let endpoint: MCPAccessIntegrity.EndpointFingerprint
        let bookmarks: [Data?]
        let jumpHosts: [JumpHost]

        struct JumpHost: Encodable {
            let id: String
            let bookmarks: [Data?]
        }
    }

    private struct Protection: Encodable {
        let domain = "berrydb.connection.protection.v1"
        let profileID: String
        let name: String
        let envColor: String?
        let environmentName: String?
        let writeConfirmation: String?
        let isReadOnly: Bool
        let asksForOwner: Bool
        let sshAcceptsNewHostKeys: Bool
        let historyEnabled: Bool
        /// Nil for the default, which is then not in the sealed text: a seal
        /// from before this option was there stays valid.
        let keepsRoutineTexts: Bool?
    }

    private struct Assistant: Encodable {
        let domain = "berrydb.connection.assistant.v1"
        let profileID: String
        let aiEnabled: Bool
        let allowSampleRows: Bool
        let autoApproveSelects: Bool
        let consentGiven: Bool
        let enabledMcpServers: String
        let trustedMcpServers: String
        let mayRunOnProduction: Bool
    }

    static func address(_ profile: ConnectionProfile) throws -> Data {
        let files: [Data?] = [
            profile.fileBookmark, profile.tlsCACertBookmark, profile.tlsClientCertBookmark,
            profile.tlsClientKeyBookmark, profile.sshKeyBookmark, profile.sshCertificateBookmark,
        ]
        let jumpHosts = profile.sshJumpHosts.map { host in
            Address.JumpHost(id: host.id.uuidString, bookmarks: [host.keyBookmark, host.certificateBookmark])
        }
        return try MCPAccessIntegrity.canonical(Address(
            profileID: profile.id.uuidString, endpoint: .init(profile), bookmarks: files, jumpHosts: jumpHosts
        ))
    }

    static func protection(_ profile: ConnectionProfile) throws -> Data {
        try MCPAccessIntegrity.canonical(Protection(
            profileID: profile.id.uuidString, name: profile.name, envColor: profile.envColor,
            environmentName: profile.environmentName, writeConfirmation: profile.writeConfirmation,
            isReadOnly: profile.isReadOnly, asksForOwner: profile.asksForOwner,
            sshAcceptsNewHostKeys: profile.sshAcceptsNewHostKeys, historyEnabled: profile.historyEnabled,
            keepsRoutineTexts: profile.keepsRoutineTexts ? nil : false
        ))
    }

    static func assistant(_ setting: AIConnectionSetting, mayRunOnProduction: Bool) throws -> Data {
        try MCPAccessIntegrity.canonical(Assistant(
            profileID: setting.profileID.uuidString, aiEnabled: setting.aiEnabled,
            allowSampleRows: setting.allowSampleRows, autoApproveSelects: setting.autoApproveSelects,
            consentGiven: setting.consentGiven, enabledMcpServers: setting.enabledMcpServers,
            trustedMcpServers: setting.trustedMcpServers, mayRunOnProduction: mayRunOnProduction
        ))
    }
}

/// A saved connection and what its seals say of it.
public struct SealedConnection: Sendable {
    /// The connection as it is stored, whoever wrote it.
    public let stored: ConnectionProfile
    /// Whether the app itself saved the address it has now.
    public let isAddressSealed: Bool
    /// Whether the app itself saved the name and the protection it has now.
    public let isProtectionSealed: Bool
    fileprivate let addressTag: Data?
    fileprivate let protectionTag: Data?
    private let key: SymmetricKey?

    /// The connection to work with: the strictest protection takes the place
    /// of one that the app did not save.
    public var profile: ConnectionProfile { isProtectionSealed ? stored : stored.withStrictProtection }

    public var isConfirmed: Bool { isAddressSealed && isProtectionSealed }

    /// Whether something else wrote what the app had sealed. False for a
    /// connection that was never sealed, such as one from a backup of an
    /// earlier version.
    public var wasChanged: Bool {
        let isOtherAddress = !isAddressSealed && addressTag != nil
        let isOtherProtection = !isProtectionSealed && protectionTag != nil
        return isOtherAddress || isOtherProtection
    }

    /// Without a key every connection counts as sealed.
    fileprivate init(row: Row, key: SymmetricKey?) throws {
        stored = try ConnectionProfile(row: row)
        addressTag = row["addressSeal"]
        protectionTag = row["protectionSeal"]
        self.key = key
        guard let key else {
            (isAddressSealed, isProtectionSealed) = (true, true)
            return
        }
        let (address, protection) = (try ConnectionIntegrity.address(stored), try ConnectionIntegrity.protection(stored))
        isAddressSealed = MCPAccessIntegrity.isValid(addressTag, payload: address, key: key)
        isProtectionSealed = MCPAccessIntegrity.isValid(protectionTag, payload: protection, key: key)
    }

    /// Whether `now` says the same in everything that is sealed.
    fileprivate func hasSameContent(as now: SealedConnection) throws -> Bool {
        let isSameAddress = try ConnectionIntegrity.address(stored) == ConnectionIntegrity.address(now.stored)
        let isSameProtection = try ConnectionIntegrity.protection(stored) == ConnectionIntegrity.protection(now.stored)
        return isSameAddress && isSameProtection
    }

    /// Whether `edited` leads where the app last saved this connection to. A
    /// form that puts an address back has forgotten its server, which is still
    /// stored.
    public func wasSealed(at edited: ConnectionProfile) -> Bool {
        guard let key else { return true }
        var addresses = [edited]
        if edited.recognition != nil, stored.recognition != nil {
            var known = edited
            known.keepServer(of: stored)
            addresses.append(known)
        }
        return addresses.contains { profile in
            guard let address = try? ConnectionIntegrity.address(profile) else { return false }
            return MCPAccessIntegrity.isValid(addressTag, payload: address, key: key)
        }
    }
}

extension ConnectionProfile {
    /// Decides what this edited connection knows of its server when it takes
    /// the place of `before`. The server can have been met while the editor
    /// was open. What is stored with an address that the app did not save is
    /// not trusted.
    public mutating func settleServer(replacing before: SealedConnection) {
        guard recognition != nil else { return }
        if !before.isAddressSealed {
            if !before.wasSealed(at: self) { forgetServer() }
        } else if before.stored.recognition != nil, before.stored.hasServer(of: self) {
            keepServer(of: before.stored)
        }
    }

    /// The same connection with every protection on and nothing recorded.
    public var withStrictProtection: ConnectionProfile {
        var strict = self
        strict.environment = .production
        strict.writeConfirmation = WriteConfirmation.everyWrite.rawValue
        strict.isReadOnly = true
        strict.asksForOwner = true
        strict.sshAcceptsNewHostKeys = false
        strict.historyEnabled = false
        strict.keepsRoutineTexts = false
        return strict
    }

    /// The same connection, protected as `other` is.
    public func withProtection(of other: ConnectionProfile) -> ConnectionProfile {
        var copy = self
        (copy.envColor, copy.environmentName) = (other.envColor, other.environmentName)
        (copy.writeConfirmation, copy.asksForOwner) = (other.writeConfirmation, other.asksForOwner)
        (copy.isReadOnly, copy.historyEnabled) = (other.isReadOnly, other.historyEnabled)
        copy.sshAcceptsNewHostKeys = other.sshAcceptsNewHostKeys
        copy.keepsRoutineTexts = other.keepsRoutineTexts
        return copy
    }

    public func hasProtection(of other: ConnectionProfile) -> Bool { withProtection(of: other) == self }
}

extension AIConnectionSetting {
    /// The assistant is off and does nothing unasked.
    public static func strict(profileID: UUID) -> AIConnectionSetting {
        AIConnectionSetting(
            profileID: profileID, aiEnabled: false, allowSampleRows: false, autoApproveSelects: false, consentGiven: false
        )
    }
}

/// Saving a connection seals it with the key the caller took from the
/// Keychain. Without a key the rows are read and written as they are.
extension BerryStore {
    private static func sealed(_ db: Database, id: UUID, key: SymmetricKey?) throws -> SealedConnection? {
        let row = try Row.fetchOne(db, sql: "SELECT * FROM connection_profile WHERE id = ?", arguments: [id])
        return try row.map { try SealedConnection(row: $0, key: key) }
    }

    private static func setTags(_ db: Database, id: UUID, address: Data?, protection: Data?) throws {
        try db.execute(
            sql: "UPDATE connection_profile SET addressSeal = ?, protectionSeal = ? WHERE id = ?",
            arguments: [address, protection, id]
        )
    }

    /// Seals the row as it reads now. A part that is not to be sealed keeps
    /// the tag of `old`.
    private static func seal(
        _ db: Database, id: UUID, address: Bool, protection: Bool, old: SealedConnection?, key: SymmetricKey
    ) throws {
        guard let stored = try ConnectionProfile.fetchOne(db, key: id) else { return }
        let newAddress = MCPAccessIntegrity.tag(try ConnectionIntegrity.address(stored), key: key)
        let newProtection = MCPAccessIntegrity.tag(try ConnectionIntegrity.protection(stored), key: key)
        try setTags(
            db, id: id, address: address ? newAddress : old?.addressTag,
            protection: protection ? newProtection : old?.protectionTag
        )
    }

    /// In the order of the list.
    public func sealedConnections(key: SymmetricKey?) throws -> [SealedConnection] {
        try read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM connection_profile ORDER BY sortOrder, createdAt")
                .map { try SealedConnection(row: $0, key: key) }
        }
    }

    public func sealedConnection(id: UUID, key: SymmetricKey?) throws -> SealedConnection? {
        try read { db in try Self.sealed(db, id: id, key: key) }
    }

    /// Saves what the person entered. A part that is not to be sealed keeps
    /// the seal it had. A copy is given what its original has sealed, so that
    /// a copy of a changed connection is a changed one.
    public func save(
        _ profile: ConnectionProfile, sealingAddress: Bool = true, sealingProtection: Bool = true, key: SymmetricKey?
    ) throws {
        try write { db in
            let old = try Self.sealed(db, id: profile.id, key: key)
            try profile.save(db)
            guard let key else { return }
            try Self.seal(db, id: profile.id, address: sealingAddress, protection: sealingProtection, old: old, key: key)
        }
    }

    /// Seals connections as they are stored, once the person confirmed them.
    /// `shown` is what the person saw: one that reads otherwise by now, or is
    /// gone, is left as it is. What was remembered of the server of a changed
    /// address is forgotten, so that the person is asked about it again.
    /// - Returns: the connections that were sealed.
    public func confirm(_ shown: [SealedConnection], key: SymmetricKey) throws -> Set<UUID> {
        try write { db in
            var confirmed: Set<UUID> = []
            for connection in shown {
                let id = connection.stored.id
                guard let now = try Self.sealed(db, id: id, key: key), try connection.hasSameContent(as: now) else { continue }
                if !now.isAddressSealed {
                    var anew = now.stored
                    anew.forgetServer()
                    try anew.updateChanges(db, from: now.stored)
                }
                try Self.seal(db, id: id, address: true, protection: true, old: now, key: key)
                confirmed.insert(id)
            }
            return confirmed
        }
    }

    /// Stores the strictest protection in place of the one in `shown`, unless
    /// the connection reads otherwise by now. The address stays as sealed as
    /// it was.
    /// - Returns: whether it was stored.
    public func keepStrictProtection(of shown: SealedConnection, key: SymmetricKey) throws -> Bool {
        let id = shown.stored.id
        return try write { db -> Bool in
            guard let now = try Self.sealed(db, id: id, key: key), try shown.hasSameContent(as: now) else { return false }
            try now.stored.withStrictProtection.update(db)
            try Self.seal(db, id: id, address: false, protection: true, old: now, key: key)
            return true
        }
    }

    /// Changes a saved connection on the app's own account, as when a file
    /// moved. What was sealed is sealed again, and nothing else becomes so.
    ///
    /// - Parameter isSamePlace: whether the connection leads to the same
    ///   database as before, though its address reads otherwise. What was kept
    ///   for it goes along then.
    public func updateConnection(
        id: UUID, key: SymmetricKey?, isSamePlace: Bool = false, _ change: (inout ConnectionProfile) -> Void
    ) throws {
        try write { db in
            guard let old = try Self.sealed(db, id: id, key: key) else { return }
            var changed = old.stored
            change(&changed)
            try changed.update(db)
            if isSamePlace { try Self.movePlace(from: old.stored, to: changed, db) }
            guard let key else { return }
            try Self.seal(
                db, id: id, address: old.isAddressSealed, protection: old.isProtectionSealed, old: old, key: key
            )
        }
    }

    /// Seals the address again where the app itself makes `after` of
    /// `before`, if the seal fitted `before`. For a caller that writes the
    /// row in the transaction of `db`, before or after this.
    static func renewAddressSeal(
        _ db: Database, from before: ConnectionProfile, to after: ConnectionProfile, key: SymmetricKey?
    ) throws {
        guard let key else { return }
        let tag = try Data.fetchOne(
            db, sql: "SELECT addressSeal FROM connection_profile WHERE id = ?", arguments: [before.id])
        guard MCPAccessIntegrity.isValid(tag, payload: try ConnectionIntegrity.address(before), key: key) else { return }
        let renewed = MCPAccessIntegrity.tag(try ConnectionIntegrity.address(after), key: key)
        try db.execute(
            sql: "UPDATE connection_profile SET addressSeal = ? WHERE id = ?", arguments: [renewed, before.id])
    }

    /// Puts a connection back as it was read, with the seals it had, unless
    /// it was deleted meanwhile.
    public func restore(_ connection: SealedConnection) throws {
        let id = connection.stored.id
        try write { db in
            guard try ConnectionProfile.exists(db, key: id) else { return }
            try connection.stored.update(db)
            try Self.setTags(db, id: id, address: connection.addressTag, protection: connection.protectionTag)
        }
    }

    /// Writes the order of a list and nothing else of its connections.
    public func setConnectionOrder(_ ids: [UUID]) throws {
        try write { db in
            for (index, id) in ids.enumerated() {
                try db.execute(sql: "UPDATE connection_profile SET sortOrder = ? WHERE id = ?", arguments: [index, id])
            }
        }
    }

    /// Seals every row as it is, for the first start with seals.
    /// `mayRunOnProduction` is the choice kept outside of the store.
    public func sealAllConnections(key: SymmetricKey, mayRunOnProduction: (UUID) -> Bool) throws {
        try write { db in
            for id in try UUID.fetchAll(db, sql: "SELECT id FROM connection_profile") {
                try Self.seal(db, id: id, address: true, protection: true, old: nil, key: key)
            }
            for setting in try AIConnectionSetting.fetchAll(db) {
                try Self.seal(db, setting, mayRunOnProduction: mayRunOnProduction(setting.profileID), key: key)
            }
        }
    }

    private static func seal(
        _ db: Database, _ setting: AIConnectionSetting, mayRunOnProduction: Bool, key: SymmetricKey
    ) throws {
        let payload = try ConnectionIntegrity.assistant(setting, mayRunOnProduction: mayRunOnProduction)
        try db.execute(
            sql: "UPDATE ai_connection_setting SET seal = ? WHERE profileID = ?",
            arguments: [MCPAccessIntegrity.tag(payload, key: key), setting.profileID]
        )
    }

    /// The assistant's settings of a connection, the strict ones in place of
    /// some that the app did not save.
    public func aiSetting(profileID: UUID, key: SymmetricKey, mayRunOnProduction: Bool) throws -> AIConnectionSetting? {
        try read { db in
            let sql = "SELECT * FROM ai_connection_setting WHERE profileID = ?"
            guard let row = try Row.fetchOne(db, sql: sql, arguments: [profileID]) else { return nil }
            let setting = try AIConnectionSetting(row: row)
            let payload = try ConnectionIntegrity.assistant(setting, mayRunOnProduction: mayRunOnProduction)
            let tag: Data? = row["seal"]
            let isSealed = MCPAccessIntegrity.isValid(tag, payload: payload, key: key)
            return isSealed ? setting : AIConnectionSetting.strict(profileID: profileID)
        }
    }

    public func saveAISetting(_ setting: AIConnectionSetting, key: SymmetricKey, mayRunOnProduction: Bool) throws {
        try write { db in
            try setting.save(db)
            try Self.seal(db, setting, mayRunOnProduction: mayRunOnProduction, key: key)
        }
    }
}
