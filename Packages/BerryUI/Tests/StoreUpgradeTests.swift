import AppKit
import GRDB
import SwiftUI
import Testing

@testable import BerryStore
@testable import BerryUI

/// The store of an earlier version as the app starts. A test holds the main
/// actor from `begin()` to its first `await`, so the upgrade cannot end before.
@MainActor
@Suite("Store that is brought up to date")
struct StoreUpgradeTests {
    private let file = TemporaryStoreFile()

    private func makeUpgrade() -> StoreUpgrade { StoreUpgrade { [path = file.path] in URL(fileURLWithPath: path) } }

    /// Applies the steps up to `last`, or all.
    private func write(upTo last: String? = nil) throws {
        var configuration = Configuration()
        configuration.prepareDatabase { db in try SQLiteVecExtension.install(into: db) }
        let queue = try DatabaseQueue(path: file.path, configuration: configuration)
        if let last { try BerryStore.migrator.migrate(queue, upTo: last) } else { try BerryStore.migrator.migrate(queue) }
        try queue.close()
    }

    private func change(_ sql: String) throws {
        let queue = try DatabaseQueue(path: file.path)
        try queue.write { try $0.execute(sql: sql) }
        try queue.close()
    }

    /// Two openings that both apply the steps would fail.
    @Test func everybodyWaitsForTheSameOpening() async throws {
        defer { file.remove() }
        try write(upTo: "v247-connection-names")
        let upgrade = makeUpgrade()
        upgrade.begin()
        upgrade.begin()
        #expect(upgrade.isRunning)
        async let first: Void = upgrade.finish()
        async let second: Void = upgrade.finish()
        _ = try await (first, second)
        #expect(!upgrade.isRunning)
        #expect(!BerryStore.needsUpgrade(path: file.path))
        #expect(try upgrade.open().allProfiles().isEmpty)
    }

    @Test func aStoreThatIsUpToDateIsNotWaitedFor() async throws {
        defer { file.remove() }
        try write()
        // As a newer version leaves it.
        try change("INSERT INTO grdb_migrations (identifier) VALUES ('v9999-later')")
        let upgrade = makeUpgrade()
        upgrade.begin()
        #expect(!upgrade.isRunning)
        try await upgrade.finish()
        #expect(try upgrade.open().allProfiles().isEmpty)
    }

    @Test func aStoreThatIsNotThereIsMadeByItsOpening() throws {
        defer { file.remove() }
        let upgrade = makeUpgrade()
        upgrade.begin()
        #expect(!upgrade.isRunning)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try upgrade.open().allProfiles().isEmpty)
    }

    @Test func theErrorReachesTheNoticeWithoutAnotherTry() async throws {
        defer { file.remove() }
        try write()
        // The step finds its tables there already.
        try change("DELETE FROM grdb_migrations WHERE identifier = 'v30-mcp-project'")
        let upgrade = makeUpgrade()
        upgrade.begin()
        await #expect(throws: BerryStore.OpenError.self) { try await upgrade.finish() }
        #expect(!upgrade.isRunning)
        // Another try would succeed now.
        try change("INSERT INTO grdb_migrations (identifier) VALUES ('v30-mcp-project')")

        let workspace = WorkspaceViewModel(upgrade: upgrade)
        #expect(workspace.store == nil)
        #expect(workspace.storeOpenFailure?.headline.contains("v30-mcp-project") == true)
        let plans = SavedPlansModel(openStore: { try upgrade.open() })
        plans.load()
        #expect(plans.failure == "BerryDB could not upgrade its data store.")
    }

    // MARK: The gate

    private final class Made {
        var count = 0
    }

    private struct Content: View {
        init(_ made: Made) { made.count += 1 }
        var body: some View { Color.clear }
    }

    private func show(_ upgrade: StoreUpgrade, _ made: Made) -> (window: NSWindow, host: NSView) {
        let host = NSHostingView(rootView: StoreGate(upgrade: upgrade) { Content(made) }.frame(width: 400, height: 300))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 300), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    @Test func theContentIsMadeOnceTheStoreIsUpToDate() async throws {
        defer { file.remove() }
        try write(upTo: "v247-connection-names")
        let upgrade = makeUpgrade(), made = Made()
        upgrade.begin()
        let (window, host) = show(upgrade, made)
        defer { window.contentView = nil }
        #expect(made.count == 0)
        try await upgrade.finish()
        try await ViewSnapshot.wait(for: host) { made.count > 0 }
    }

    /// In the first layout, so no frame comes before it.
    @Test func theContentIsThereAtOnceWithoutAnUpgrade() throws {
        defer { file.remove() }
        try write()
        let upgrade = makeUpgrade(), made = Made()
        upgrade.begin()
        let (window, _) = show(upgrade, made)
        defer { window.contentView = nil }
        #expect(made.count > 0)
    }

    @Test(.enabled(if: ViewSnapshot.folder != nil)) func picture() async throws {
        try await ViewSnapshot.write(
            "store-upgrade", size: WorkspaceView.minimumSize, settle: .milliseconds(800),
            LateProgress(text: L("Updating saved data for this version…"))
        )
    }
}
