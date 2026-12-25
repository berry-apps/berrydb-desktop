import BerryDataSourceKit
import SwiftUI

/// Status bar for a `DataSourceResultBuffer` (Mongo shell results, and
/// Task 14's Qdrant parity pass) — sibling of `BufferStatusBar` for the
/// NoSQL buffer type, reusing its `format(_:)` duration formatter so both
/// read identically instead of duplicating the logic.
struct DataSourceStatusBar: View {
    let buffer: DataSourceResultBuffer
    var showsProductionBadge = false
    var writeError: String? = nil
    /// False in a query tab that has not run anything: its buffer still waits
    /// for the first result.
    var isRunning = true
    /// The tab shows a collection and has no field for a query.
    var isBrowsing = false

    /// Without a next page it was a search that names no size, for which the
    /// server chooses a small one.
    static func wayToTheOthers(_ stats: DataSourceStats, isBrowsing: Bool, bundle: Bundle = berryModuleBundle) -> String {
        if isBrowsing {
            String(localized: "Only the first items are shown. Search for others in a new query tab.", bundle: bundle)
        } else if stats.nextPageToken == nil {
            String(localized: "Not every item that matches is shown. Add \"size\" to the search to see more.", bundle: bundle)
        } else {
            String(localized: "Not every item that matches is shown. Narrow the query to see the others.", bundle: bundle)
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            if showsProductionBadge { ProductionBadge() }
            switch buffer.state {
            case .running where !isRunning:
                Text(L("Not run yet")).foregroundStyle(.secondary)
            case .running:
                ProgressView().controlSize(.small)
                Text(L("Running…"))
            case .complete:
                Text(L("\(buffer.itemCount) items"))
                if let stats = buffer.stats, stats.isCutShort {
                    Label(L("More items left out"), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .help(Self.wayToTheOthers(stats, isBrowsing: isBrowsing))
                }
                if let stats = buffer.stats {
                    Text(BufferStatusBar.format(stats.duration)).foregroundStyle(.secondary)
                }
                if let missing = buffer.stats?.missing?.localizedDescription {
                    Image(systemName: "exclamationmark.triangle.fill").accessibilityHidden(true).foregroundStyle(.orange)
                    Text(missing).lineLimit(1).textSelection(.enabled).help(missing)
                }
            case .cancelled:
                Text(L("Stopped — kept \(buffer.itemCount) received items"))
            case .failed(let message):
                Image(systemName: "exclamationmark.triangle.fill").accessibilityHidden(true).foregroundStyle(.red)
                Text(message).lineLimit(1).textSelection(.enabled).help(message)
            }
            if let writeError {
                Image(systemName: "exclamationmark.triangle.fill").accessibilityHidden(true).foregroundStyle(.red)
                Text(writeError).lineLimit(1).textSelection(.enabled).help(writeError)
            }
            Spacer()
        }
        .font(.caption)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(.bar)
    }
}
