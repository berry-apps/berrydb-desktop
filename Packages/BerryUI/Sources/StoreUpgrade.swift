import BerryDriverKit
import BerryStore
import Foundation
import Observation
import SwiftUI

/// Brings the store of an earlier version up to date, once in a run of the app
/// and before anything else opens it. That can take seconds where the history
/// is long, so it runs off the main actor and the windows say so meanwhile.
///
/// Every opening of the default store waits for it. Two openings that both
/// apply steps fail with "table already exists" or "duplicate column name".
///
/// Quitting does not wait. Each step is one transaction, and SQLite leaves out
/// what was not committed (https://www.sqlite.org/wal.html), so the next start
/// begins with the step that was cut short.
@MainActor
@Observable
public final class StoreUpgrade {
    public static let shared = StoreUpgrade()

    private(set) var isRunning = false
    @ObservationIgnored private var failure: (any Error)?
    @ObservationIgnored private var task: Task<Void, any Error>?
    let url: () throws -> URL

    init(url: @escaping () throws -> URL = { try BerryStore.defaultStoreURL() }) { self.url = url }

    /// Does nothing for a store that is up to date, and for one that is not
    /// there or cannot be read now: `open()` makes it or says why.
    public func begin() {
        guard task == nil, let path = try? url().path, BerryStore.needsUpgrade(path: path) else { return }
        isRunning = true
        task = Task {
            defer { isRunning = false }
            do {
                try await DispatchQueue(label: "dev.berrydb.store.open").answer { _ = try BerryStore(path: path) }
            } catch {
                failure = error
                throw error
            }
        }
    }

    /// Returns once the store can be opened, and throws what stopped the
    /// upgrade.
    public func finish() async throws { try await task?.value }

    /// The store, on a connection of its own. After an upgrade that failed it
    /// throws that error: another try would take as long again, on the main
    /// actor. The next start of the app tries again.
    func open() throws -> BerryStore {
        assert(!isRunning, "the store is opened while it is brought up to date")
        if let failure { throw failure }
        return try BerryStore(path: url().path)
    }
}

/// Makes `content`, which opens the store, once the store is up to date.
public struct StoreGate<Content: View>: View {
    private let upgrade: StoreUpgrade
    private let content: () -> Content

    public init(upgrade: StoreUpgrade = .shared, @ViewBuilder content: @escaping () -> Content) {
        self.upgrade = upgrade
        self.content = content
    }

    public var body: some View {
        if upgrade.isRunning {
            LateProgress(text: L("Updating saved data for this version…"))
        } else {
            content()
        }
    }
}
