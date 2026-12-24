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

    @Test func theTextsAreTranslated() throws {
        let vietnamese = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj").flatMap(Bundle.init(path:)))
        for text in [
            "More items left out", "Not every item that matches is shown. Narrow the query to see the others.",
        ] {
            #expect(vietnamese.localizedString(forKey: text, value: "", table: nil) != text)
            #expect(!vietnamese.localizedString(forKey: text, value: "", table: nil).isEmpty)
        }
    }
}
