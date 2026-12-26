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
