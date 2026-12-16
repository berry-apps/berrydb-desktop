import BerryCredentials
import Foundation
import Synchronization

/// Turns the audited query of a call into the record's digest under the install key.
public final class MCPAuditDigester: Sendable {
    private let keyStore: MCPAuditKeyStore
    private let diagnostics: @Sendable (String) -> Void
    private let warned = Mutex(false)
    /// Serial, so a read stalled on a Keychain prompt holds one thread and
    /// later calls queue behind it instead of each taking another thread.
    private let keyReads = DispatchQueue(label: "dev.berrydb.mcp.audit-key-read")

    public init(keyStore: MCPAuditKeyStore, diagnostics: @escaping @Sendable (String) -> Void) {
        self.keyStore = keyStore
        self.diagnostics = diagnostics
    }

    /// Reads the key on every call, with no caching: the helper reads its
    /// integrity key from the Keychain on every request as well, and a key the
    /// app creates later must apply to the next call without restarting the
    /// helper. A nil query never touches the key store. Without a key the
    /// record carries no digest, and that is reported once per instance.
    ///
    /// The read runs on `keyReads`, not on the caller's thread. Apple's
    /// `SecItemCopyMatching` reference says the call blocks the calling
    /// thread (https://developer.apple.com/documentation/security/secitemcopymatching(_:_:)),
    /// and the read can wait on a Keychain dialog; on a Swift concurrency
    /// thread that wait would take a thread from the shared pool.
    /// There is no cancellation check: a cancelled tool call still writes its
    /// audit record, and the record keeps its digest.
    public func digest(_ query: MCPAuditQuery?) async -> String? {
        guard let query else { return nil }
        return await withCheckedContinuation { continuation in
            keyReads.async { continuation.resume(returning: self.digestReadingKey(query)) }
        }
    }

    private func digestReadingKey(_ query: MCPAuditQuery) -> String? {
        guard let key = keyStore.load() else {
            let first = warned.withLock { warned -> Bool in
                defer { warned = true }
                return !warned
            }
            if first { diagnostics("audit digest key unavailable: records carry no digest") }
            return nil
        }
        return MCPAuditDigest(key: key).digest(query)
    }
}
