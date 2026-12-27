@testable import BerryCredentials
import Foundation
import Synchronization
import Testing

/// The policy that moves secrets from the legacy keychain to the data
/// protection keychain, run against in-memory keychains.
@Suite("Migrating keychain")
struct MigratingKeychainTests {
    /// A keychain held in memory. `failure` makes every call fail with that
    /// error, the way the data protection keychain answers a process without
    /// a keychain access group entitlement.
    final class MemoryKeychain: KeychainBackend {
        private struct State {
            var items: [KeychainItem: Data] = [:]
            var calls = 0
        }

        private let state = Mutex(State())
        private let failure: KeychainBackendError?

        init(failure: KeychainBackendError? = nil, items: [KeychainItem: Data] = [:]) {
            self.failure = failure
            state.withLock { $0.items = items }
        }

        var items: [KeychainItem: Data] { state.withLock { $0.items } }
        var calls: Int { state.withLock { $0.calls } }

        func read(_ item: KeychainItem) throws -> Data? {
            try state.withLock {
                $0.calls += 1
                if let error = failure { throw error }
                return $0.items[item]
            }
        }

        func write(_ data: Data, to item: KeychainItem) throws {
            try state.withLock {
                $0.calls += 1
                if let error = failure { throw error }
                $0.items[item] = data
            }
        }

        func delete(_ item: KeychainItem) throws {
            try state.withLock {
                $0.calls += 1
                if let error = failure { throw error }
                $0.items[item] = nil
            }
        }
    }

    private let item = KeychainItem(service: "dev.berrydb.db.aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
    private let secret = Data("secret".utf8)

    /// A process signed with the keychain access group.
    private func entitled(_ dataProtection: any KeychainBackend, _ legacy: any KeychainBackend) -> MigratingKeychain {
        MigratingKeychain(dataProtection: dataProtection, legacy: legacy, hasAccessGroupEntitlement: true)
    }

    /// Without the keychain access group entitlement every secret stays
    /// where earlier versions stored it, and the data protection keychain is
    /// never asked.
    @Test func missingEntitlementFallsBackToLegacy() throws {
        let dataProtection = MemoryKeychain(items: [item: Data("unused".utf8)])
        let legacy = MemoryKeychain(items: [item: secret])
        let keychain = MigratingKeychain(dataProtection: dataProtection, legacy: legacy, hasAccessGroupEntitlement: false)
        let other = KeychainItem(service: "dev.berrydb.mcp.access-key", account: "berrydb.mcp")

        #expect(try keychain.read(item) == secret)
        try keychain.write(Data("key".utf8), to: other)
        try keychain.delete(item)

        #expect(legacy.items == [other: Data("key".utf8)])
        #expect(dataProtection.calls == 0)
    }

    @Test func legacyItemMovesOnFirstRead() throws {
        let dataProtection = MemoryKeychain()
        let legacy = MemoryKeychain(items: [item: secret])
        let keychain = entitled(dataProtection, legacy)

        #expect(try keychain.read(item) == secret)

        #expect(dataProtection.items == [item: secret])
        #expect(legacy.items == [item: secret])
        #expect(try keychain.read(item) == secret)
    }

    @Test func dataProtectionItemWins() throws {
        let dataProtection = MemoryKeychain(items: [item: secret])
        let legacy = MemoryKeychain(items: [item: Data("stale".utf8)])
        let keychain = entitled(dataProtection, legacy)

        #expect(try keychain.read(item) == secret)
        #expect(legacy.items == [item: Data("stale".utf8)])
    }

    /// With the entitlement present, a missing-entitlement answer is not
    /// taken as a reason to store secrets in the legacy keychain from then
    /// on: a read falls back to the legacy item without moving it, a write
    /// fails, and the next call asks the data protection keychain again.
    @Test func missingEntitlementWithTheEntitlementPresentDoesNotSwitchToLegacy() throws {
        let dataProtection = MemoryKeychain(failure: .missingEntitlement)
        let legacy = MemoryKeychain(items: [item: secret])
        let keychain = entitled(dataProtection, legacy)
        let other = KeychainItem(service: "dev.berrydb.mcp.access-key", account: "berrydb.mcp")

        #expect(try keychain.read(item) == secret)
        #expect(throws: KeychainBackendError.missingEntitlement) { try keychain.write(Data("key".utf8), to: other) }
        #expect(try keychain.read(item) == secret)

        #expect(legacy.items == [item: secret])
        #expect(dataProtection.calls == 3)
    }

    /// The move never deletes the legacy item, so a refused copy leaves it in
    /// place and the next read tries the move again.
    @Test func aFailedMoveKeepsTheLegacyItem() throws {
        final class RefusesWrites: KeychainBackend {
            let writes = Mutex(0)
            func read(_ item: KeychainItem) throws -> Data? { nil }
            func write(_ data: Data, to item: KeychainItem) throws {
                writes.withLock { $0 += 1 }
                throw KeychainBackendError.missingEntitlement
            }
            func delete(_ item: KeychainItem) throws {}
        }
        let dataProtection = RefusesWrites()
        let legacy = MemoryKeychain(items: [item: secret])
        let keychain = entitled(dataProtection, legacy)

        #expect(try keychain.read(item) == secret)
        #expect(try keychain.read(item) == secret)

        #expect(legacy.items == [item: secret])
        #expect(dataProtection.writes.withLock { $0 } == 2)
    }

    /// A read the data protection keychain refuses for any other reason is
    /// reported, not taken for "no secret stored".
    @Test func anotherReadFailureIsReported() {
        let dataProtection = MemoryKeychain(failure: .unexpectedStatus(-25308))
        let legacy = MemoryKeychain(items: [item: secret])
        let keychain = entitled(dataProtection, legacy)

        #expect(throws: KeychainBackendError.unexpectedStatus(-25308)) { try keychain.read(item) }
    }

    @Test func writeGoesToDataProtectionAndDropsTheLegacyCopy() throws {
        let dataProtection = MemoryKeychain()
        let legacy = MemoryKeychain(items: [item: Data("old".utf8)])
        let keychain = entitled(dataProtection, legacy)

        try keychain.write(secret, to: item)

        #expect(dataProtection.items == [item: secret])
        #expect(legacy.items.isEmpty)
    }

    @Test func deleteRemovesBothCopies() throws {
        let dataProtection = MemoryKeychain(items: [item: secret])
        let legacy = MemoryKeychain(items: [item: Data("old".utf8)])
        let keychain = entitled(dataProtection, legacy)

        try keychain.delete(item)

        #expect(dataProtection.items.isEmpty)
        #expect(legacy.items.isEmpty)
        #expect(try keychain.read(item) == nil)
    }

    /// A backend that holds nothing and refuses every write with a status
    /// the Security framework can return (`errSecInteractionNotAllowed`).
    final class RefusesWritesOnly: KeychainBackend {
        func read(_ item: KeychainItem) throws -> Data? { nil }
        func write(_ data: Data, to item: KeychainItem) throws { throw KeychainBackendError.unexpectedStatus(-25308) }
        func delete(_ item: KeychainItem) throws {}
    }

    /// The routing seen in the system log of a sandboxed, entitled process:
    /// legacy and data protection calls reach one store. A delete through
    /// either backend removes what the other wrote.
    @Test func sharedStoreWriteThenReadReturnsTheValue() throws {
        let store = MemoryKeychain()
        let keychain = entitled(store, store)

        try keychain.write(secret, to: item)

        #expect(try keychain.read(item) == secret)
    }

    @Test func sharedStoreOverwriteReadsBackTheNewValue() throws {
        let store = MemoryKeychain(items: [item: Data("old".utf8)])
        let keychain = entitled(store, store)

        try keychain.write(secret, to: item)

        #expect(try keychain.read(item) == secret)
    }

    @Test func sharedStoreDeleteRemovesTheItem() throws {
        let store = MemoryKeychain(items: [item: secret])
        let keychain = entitled(store, store)

        try keychain.delete(item)

        #expect(try keychain.read(item) == nil)
    }

    /// A refused copy is logged; the value is returned and the legacy item
    /// is untouched.
    @Test func aFailedMoveReturnsTheValueAndLeavesTheLegacyItem() throws {
        let legacy = MemoryKeychain(items: [item: secret])
        let keychain = entitled(RefusesWritesOnly(), legacy)

        #expect(try keychain.read(item) == secret)

        #expect(legacy.items == [item: secret])
    }

    /// A successful move keeps the legacy item; reads prefer the data
    /// protection copy and the next write removes the legacy one.
    @Test func aMoveLeavesTheLegacyItemUntilTheNextWrite() throws {
        let dataProtection = MemoryKeychain()
        let legacy = MemoryKeychain(items: [item: secret])
        let keychain = entitled(dataProtection, legacy)

        #expect(try keychain.read(item) == secret)
        #expect(dataProtection.items == [item: secret])
        #expect(legacy.items == [item: secret])

        let updated = Data("updated".utf8)
        try keychain.write(updated, to: item)

        #expect(legacy.items.isEmpty)
        #expect(try keychain.read(item) == updated)
    }

    /// A refused write throws, and the legacy copy is already gone because
    /// the delete comes first.
    @Test func aFailedWriteThrowsAfterTheLegacyDelete() {
        let legacy = MemoryKeychain(items: [item: Data("old".utf8)])
        let keychain = entitled(RefusesWritesOnly(), legacy)

        #expect(throws: KeychainBackendError.unexpectedStatus(-25308)) { try keychain.write(secret, to: item) }
        #expect(legacy.items.isEmpty)
    }

    // MARK: The move at the first start

    private static let accessKey = KeychainItem(service: "dev.berrydb.mcp.access-key", account: "berrydb.mcp")
    private static let auditKey = KeychainItem(service: "dev.berrydb.mcp.audit-key", account: "berrydb.mcp")
    private static let sealKey = KeychainItem(service: "dev.berrydb.connection-seal-key", account: "berrydb.mcp")

    /// `items` without the mark.
    private func secrets(in keychain: MemoryKeychain) -> [KeychainItem: Data] {
        keychain.items.filter { $0.key != MigratingKeychain.moveMark }
    }

    @Test func theMoveCopiesWhatIsMissingAndEndsTheReadOfTheLegacyKeychain() throws {
        let other = KeychainItem(service: "dev.berrydb.ssh.aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
        let later = KeychainItem(service: "dev.berrydb.db.ffffffff-bbbb-cccc-dddd-eeeeeeeeeeee")
        let dataProtection = MemoryKeychain(items: [other: Data("kept".utf8)])
        let legacy = MemoryKeychain(items: [item: secret, other: Data("stale".utf8), later: secret])

        entitled(dataProtection, legacy).moveOnce([item, other])
        #expect(secrets(in: dataProtection) == [item: secret, other: Data("kept".utf8)])

        // Another start of the app reads the mark that was stored.
        let calls = legacy.calls
        let next = entitled(dataProtection, legacy)
        next.moveOnce([item, other, later])
        #expect(try next.read(later) == nil)
        #expect(try next.read(item) == secret)
        #expect(legacy.calls == calls)
    }

    /// An import brings connections whose secrets the first move did not
    /// know. What was stored since then stays.
    @Test func anImportHasTheSecretsMovedAgain() throws {
        let imported = KeychainItem(service: "dev.berrydb.db.ffffffff-bbbb-cccc-dddd-eeeeeeeeeeee")
        let dataProtection = MemoryKeychain()
        let legacy = MemoryKeychain(items: [item: secret, imported: secret, Self.sealKey: secret])
        let keychain = entitled(dataProtection, legacy)
        keychain.moveOnce([item])
        try dataProtection.write(Data("new".utf8), to: item)
        #expect(try keychain.read(imported) == nil)

        keychain.forgetMove()
        keychain.moveOnce([item, imported, Self.sealKey])
        #expect(secrets(in: dataProtection) == [item: Data("new".utf8), imported: secret])
        #expect(dataProtection.items[MigratingKeychain.moveMark] != nil)
    }

    /// Holds one item back, as macOS does when the person refuses the read.
    final class RefusesOneRead: KeychainBackend {
        let refused: KeychainItem
        let isRefusing = Mutex(true)
        let kept: MemoryKeychain

        init(refused: KeychainItem, kept: MemoryKeychain) {
            self.refused = refused
            self.kept = kept
        }

        func read(_ item: KeychainItem) throws -> Data? {
            if item == refused, isRefusing.withLock({ $0 }) { throw KeychainBackendError.unexpectedStatus(-128) }
            return try kept.read(item)
        }

        func write(_ data: Data, to item: KeychainItem) throws { try kept.write(data, to: item) }
        func delete(_ item: KeychainItem) throws { try kept.delete(item) }
    }

    /// What could not be read is read when it is used, not at a later start.
    @Test func aRefusedItemIsTriedAgainWhenItIsUsed() throws {
        let other = KeychainItem(service: "dev.berrydb.ssh.aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
        let dataProtection = MemoryKeychain()
        let legacy = RefusesOneRead(refused: item, kept: MemoryKeychain(items: [item: secret]))
        entitled(dataProtection, legacy).moveOnce([item, other])
        #expect(secrets(in: dataProtection).isEmpty)

        legacy.isRefusing.withLock { $0 = false }
        try legacy.kept.write(Data("late".utf8), to: other)
        let calls = legacy.kept.calls
        let next = entitled(dataProtection, legacy)
        next.moveOnce([item, other])
        #expect(legacy.kept.calls == calls)
        #expect(secrets(in: dataProtection).isEmpty)

        #expect(try next.read(item) == secret)
        #expect(secrets(in: dataProtection) == [item: secret])
        #expect(try next.read(other) == nil)
    }

    /// Without the mark in place the next start moves again.
    @Test func aMoveThatCannotBeMarkedIsDoneAgain() throws {
        let legacy = MemoryKeychain(items: [item: secret])
        let keychain = entitled(RefusesWritesOnly(), legacy)
        keychain.moveOnce([item])
        #expect(try keychain.read(item) == secret)
    }

    /// The app makes these itself, so only its own keychain counts.
    @Test(arguments: [Self.accessKey, Self.auditKey, Self.sealKey])
    func aKeyOfTheAppIsNeverTakenFromTheLegacyKeychain(key: KeychainItem) throws {
        let dataProtection = MemoryKeychain()
        let legacy = MemoryKeychain(items: [key: Data(repeating: 1, count: 32)])
        let keychain = entitled(dataProtection, legacy)

        #expect(try keychain.read(key) == nil)
        #expect(dataProtection.items.isEmpty)
        #expect(legacy.calls == 0)
    }

    @Test func aBuildWithoutTheEntitlementMovesNothing() {
        let dataProtection = MemoryKeychain()
        let legacy = MemoryKeychain(items: [item: secret])
        MigratingKeychain(dataProtection: dataProtection, legacy: legacy, hasAccessGroupEntitlement: false).moveOnce([item])
        #expect(dataProtection.calls == 0)
        #expect(legacy.calls == 0)
    }

    // MARK: A change during the copy

    /// A legacy keychain whose read, once it has the value, waits until
    /// `meanwhile` is done, as it does while macOS asks the person.
    final class PausingKeychain: KeychainBackend {
        let kept: MemoryKeychain
        let meanwhile = Mutex<(@Sendable () throws -> Void)?>(nil)

        init(items: [KeychainItem: Data]) { kept = MemoryKeychain(items: items) }

        func read(_ item: KeychainItem) throws -> Data? {
            let value = try kept.read(item)
            let work = meanwhile.withLock { work -> (@Sendable () throws -> Void)? in
                defer { work = nil }
                return work
            }
            try work?()
            return value
        }

        func write(_ data: Data, to item: KeychainItem) throws { try kept.write(data, to: item) }
        func delete(_ item: KeychainItem) throws { try kept.delete(item) }
    }

    @Test func aPasswordSavedDuringTheCopyIsKept() throws {
        let updated = Data("updated".utf8)
        let dataProtection = MemoryKeychain()
        let legacy = PausingKeychain(items: [item: secret])
        let keychain = entitled(dataProtection, legacy)
        legacy.meanwhile.withLock { [item] in $0 = { try keychain.write(updated, to: item) } }

        #expect(try keychain.read(item) == updated)
        #expect(dataProtection.items == [item: updated])
    }

    @Test func aPasswordDeletedDuringTheCopyStaysDeleted() throws {
        let dataProtection = MemoryKeychain()
        let legacy = PausingKeychain(items: [item: secret])
        let keychain = entitled(dataProtection, legacy)
        legacy.meanwhile.withLock { [item] in $0 = { try keychain.delete(item) } }

        #expect(try keychain.read(item) == nil)
        #expect(dataProtection.items.isEmpty)
        #expect(try keychain.read(item) == nil)
    }

    @Test func aChangeDuringTheMoveCountsToo() throws {
        let dataProtection = MemoryKeychain()
        let legacy = PausingKeychain(items: [item: secret])
        let keychain = entitled(dataProtection, legacy)
        legacy.meanwhile.withLock { [item] in $0 = { try keychain.delete(item) } }

        keychain.moveOnce([item])
        #expect(secrets(in: dataProtection).isEmpty)
        #expect(try keychain.read(item) == nil)
    }

    /// macOS can refuse to delete an item of another build. Once the legacy
    /// keychain is not read any more, that keeps nothing in use.
    @Test func aLegacyItemThatCannotBeDeletedCountsOnlyBeforeTheMove() throws {
        final class RefusesDeletes: KeychainBackend {
            func read(_ item: KeychainItem) throws -> Data? { nil }
            func write(_ data: Data, to item: KeychainItem) throws {}
            func delete(_ item: KeychainItem) throws { throw KeychainBackendError.unexpectedStatus(-25244) }
        }
        let dataProtection = MemoryKeychain(items: [item: secret])
        let keychain = entitled(dataProtection, RefusesDeletes())
        #expect(throws: KeychainBackendError.unexpectedStatus(-25244)) { try keychain.delete(item) }
        #expect(dataProtection.items.isEmpty)

        try keychain.write(secret, to: item)
        keychain.moveOnce([item])
        try keychain.delete(item)
        #expect(secrets(in: dataProtection).isEmpty)
    }

    /// The test runner is not signed with the keychain access group, so the
    /// shared instance uses the legacy keychain only.
    @Test func theEntitlementIsReadFromTheRunningProcess() {
        #expect(!MigratingKeychain.processHasAccessGroupEntitlement(MigratingKeychain.accessGroup))
    }

    /// The policy relies on this answer to keep an unentitled build on the
    /// legacy keychain; any other status would make every read fail. The
    /// test runner has no keychain access group entitlement, so this pins
    /// the answer on whichever macOS runs the suite. It reads an item that
    /// does not exist and writes nothing.
    @Test func unentitledProcessIsRefusedTheDataProtectionKeychain() {
        let keychain = DataProtectionKeychain(accessGroup: MigratingKeychain.accessGroup)
        let item = KeychainItem(service: "dev.berrydb.test.\(UUID().uuidString)")

        #expect(throws: KeychainBackendError.missingEntitlement) { try keychain.read(item) }
    }
}
