import BerryAppGroup
import BerryCore
import BerryCredentials
import BerryStore
import CryptoKit
import Foundation
import Synchronization

/// The key that seals the saved connections, one for all windows. It is made
/// at the first start that finds none, which seals every connection as it is,
/// and stays from then on. Nothing removes it: without it the next start would
/// seal whatever the store holds.
final class ConnectionSeals: Sendable {
    enum State: Sendable {
        /// Nothing is saved yet, or the Keychain keeps no new key. The
        /// connections are used as they are stored.
        case off
        case on(SymmetricKey)
        /// The Keychain did not answer, so no seal can be checked.
        case locked
    }

    enum Check: Sendable {
        /// The connection to use. It is a strict one in place of `unconfirmed`
        /// where the protection is not the one the app saved.
        case passed(ConnectionProfile, unconfirmed: SealedConnection?)
        /// Its address is not the one the app saved.
        case changed(SealedConnection)
        case locked
        /// It is no longer stored.
        case gone
        /// The store did not answer, for the reason given.
        case unreadable(String)
    }

    struct Refusal: LocalizedError {
        let errorDescription: String?

        static var locked: Refusal {
            Refusal(errorDescription: L("BerryDB could not read its key in the Keychain, so it cannot tell whether a saved connection was changed. Restart the Mac and try again."))
        }
    }

    static let shared = ConnectionSeals(keys: .connections, lockFolder: DataDirectory.current())

    private let keys: MCPAccessKeyStore?
    private let known = Mutex<State?>(nil)

    /// The folder whose lock is held while the key is made, since two copies
    /// of the app can start at the same moment with one store.
    private let lockFolder: URL?

    /// Without `keys` nothing is sealed.
    init(keys: MCPAccessKeyStore?, lockFolder: URL? = nil) {
        self.keys = keys
        self.lockFolder = lockFolder
    }

    var isUsed: Bool { keys != nil }

    /// Asks the Keychain once, which can block, and again after it refused if
    /// `retrying`.
    func state(for store: BerryStore, retrying: Bool = true) -> State {
        guard let keys else { return .off }
        return known.withLock { known -> State in
            if let state = known {
                guard case .locked = state, retrying else { return state }
            }
            known = load(keys, sealing: store)
            return known ?? .off
        }
    }

    private func load(_ keys: MCPAccessKeyStore, sealing store: BerryStore) -> State? {
        if let key = keys.load() { return .on(key) }
        guard let lockFolder else { return Self.makeKey(keys, sealing: store) }
        do {
            return try DataDirectoryMigration.withImportLock(in: lockFolder) { Self.makeKey(keys, sealing: store) }
        } catch {
            // Only taking the lock can throw. Going without is better than
            // connections that are never sealed.
            return Self.makeKey(keys, sealing: store)
        }
    }

    /// Asks for the key once more, since another copy of the app can have
    /// made it meanwhile. Nil while the store is empty: the first connection
    /// decides.
    private static func makeKey(_ keys: MCPAccessKeyStore, sealing store: BerryStore) -> State? {
        let new = SymmetricKey(size: .bits256)
        do {
            if let key = try keys.loadForRotation() { return .on(key) }
        } catch MCPAccessKeyStore.KeyError.invalidStoredKey {
            // The app stores no such item. Under a new key every connection
            // has to be confirmed.
            do { try keys.replace(with: new) } catch { return .locked }
            return .on(new)
        } catch {
            return .locked
        }
        do {
            guard try !store.allProfiles().isEmpty else { return nil }
            // The key is stored last. When this is cut short there is none,
            // and the next start seals again.
            try store.sealAllConnections(key: new) { ProductionAutoRun.isChosen(for: $0, defaults: .standard) }
            try keys.replace(with: new)
            return .on(new)
        } catch {
            return .off
        }
    }

    /// The key to seal with, nil when nothing is sealed.
    func key(for store: BerryStore) throws -> SymmetricKey? {
        switch state(for: store) {
        case .off: return nil
        case .on(let key): return key
        case .locked: throw Refusal.locked
        }
    }

    /// The key if it is at hand, without waiting for the Keychain.
    var keyAtHand: SymmetricKey? {
        let state: State? = known.withLockIfAvailable { $0 } ?? nil
        guard case .on(let key)? = state else { return nil }
        return key
    }

    /// Reads the stored connection again and checks it.
    func check(_ profile: ConnectionProfile, in store: BerryStore, retrying: Bool = true) -> Check {
        switch state(for: store, retrying: retrying) {
        case .off: return .passed(profile, unconfirmed: nil)
        case .locked: return .locked
        case .on(let key):
            do {
                guard let saved = try store.sealedConnection(id: profile.id, key: key) else { return .gone }
                guard saved.isAddressSealed else { return .changed(saved) }
                return .passed(saved.profile, unconfirmed: saved.isProtectionSealed ? nil : saved)
            } catch {
                return .unreadable(error.localizedDescription)
            }
        }
    }

    /// Refuses a connection that is to be sealed for something else while a
    /// part of it is not confirmed.
    func requireIntact(_ profile: ConnectionProfile, in store: BerryStore) throws {
        _ = try verified(profile, in: store)
        guard case .passed(_, unconfirmed: .some(_)) = check(profile, in: store) else { return }
        throw Refusal(errorDescription: L("BerryDB cannot tell whether the name and the protection of “\(profile.name)” are as you saved them. Open its settings first and choose which ones apply."))
    }

    /// The connection to use where nobody can be asked about it.
    func verified(_ profile: ConnectionProfile, in store: BerryStore) throws -> ConnectionProfile {
        switch check(profile, in: store) {
        case .passed(let saved, _): return saved
        case .locked: throw Refusal.locked
        case .gone: throw Refusal(errorDescription: L("The saved connection for this database is unavailable."))
        case .unreadable(let reason): throw Refusal(errorDescription: reason)
        case .changed:
            throw Refusal(errorDescription: L("The address of “\(profile.name)” changed since it was saved, so its password was not used. Connect to it once in a window to check it."))
        }
    }
}
