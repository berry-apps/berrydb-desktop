import AppKit
import BerryDataSourceKit
import SwiftUI
import Testing

@testable import BerryUI

@MainActor
@Suite("Status bar of a data source")
struct DataSourceStatusBarTests {
    private func bar(_ stats: DataSourceStats) async -> some View {
        let buffer = DataSourceResultBuffer()
        buffer.consume(AsyncThrowingStream { continuation in
            continuation.yield(.items((1...3).map { .object([("_id", .int($0))]) }))
            continuation.yield(.complete(stats))
            continuation.finish()
        })
        await buffer.waitUntilFinished()
        return DataSourceStatusBar(buffer: buffer)
    }

    /// The bar has nothing else to tell the two apart by.
    @Test func saysThatItemsAreLeftOut() async throws {
        let size = CGSize(width: 520, height: 28)
        let whole = await bar(DataSourceStats(itemsReturned: 3, duration: .milliseconds(12)))
        let cut = await bar(DataSourceStats(itemsReturned: 3, duration: .milliseconds(12), nextPageToken: "next"))

        #expect(
            try await ViewSnapshot.picture(of: whole, size: size).tiffRepresentation
                != ViewSnapshot.picture(of: cut, size: size).tiffRepresentation
        )
        try await ViewSnapshot.write("data-source-whole", size: size, whole)
        try await ViewSnapshot.write("data-source-cut-short", size: size, cut)
    }

    @Test func aTabThatRanNothingDoesNotSayThatItRuns() throws {
        func showsProgress(_ view: some View) -> Bool {
            let host = NSHostingView(rootView: view)
            host.frame = CGRect(x: 0, y: 0, width: 700, height: 500)
            let window = NSWindow(contentRect: host.frame, styleMask: [], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded()
            var views: [NSView] = [host]
            while let view = views.popLast() {
                if view is NSProgressIndicator { return true }
                views += view.subviews
            }
            return false
        }
        #expect(showsProgress(DataSourceStatusBar(buffer: DataSourceResultBuffer())))
        #expect(!showsProgress(QdrantQueryTabView(
            state: QdrantQueryTabState(title: "Query"), session: nil, isProduction: false, collections: [],
            onApplyWrites: { _ in DataSourceBatchOutcome(succeeded: 0, outcome: .cancelled) }
        )))
        #expect(!showsProgress(ElasticsearchQueryTabView(
            state: ElasticsearchQueryTabState(title: "Query"), session: nil, isProduction: false, collections: [],
            onApplyWrites: { _ in DataSourceBatchOutcome(succeeded: 0, outcome: .cancelled) }
        )))
    }

    @Test func theTextsAreTranslated() throws {
        let vietnamese = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj").flatMap(Bundle.init(path:)))
        let label = "More items left out"
        #expect(vietnamese.localizedString(forKey: label, value: label, table: nil) != label)
    }

    /// Each names something that can be done in that tab.
    @Test func theHelpFitsTheTab() throws {
        let page = DataSourceStats(itemsReturned: 500, duration: .zero, nextPageToken: "next")
        let search = DataSourceStats(itemsReturned: 10, duration: .zero, isCutShort: true)
        let vietnamese = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj").flatMap(Bundle.init(path:)))
        for (stats, isBrowsing, advice) in [(page, true, "query tab"), (page, false, "Narrow"), (search, false, "\"size\"")] {
            let text = DataSourceStatusBar.wayToTheOthers(stats, isBrowsing: isBrowsing, bundle: try ExternalToolFixture.english())
            #expect(text.contains(advice))
            #expect(DataSourceStatusBar.wayToTheOthers(stats, isBrowsing: isBrowsing, bundle: vietnamese) != text)
        }
    }
}
