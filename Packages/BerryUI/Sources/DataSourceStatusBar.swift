import BerryCore
import BerryDataSourceKit
import SwiftUI

/// Status bar for a `DataSourceResultBuffer` (Mongo shell results, and
/// Task 14's Qdrant parity pass) — sibling of `BufferStatusBar` for the
/// NoSQL buffer type, reusing its `format(_:)` duration formatter so both
/// read identically instead of duplicating the logic.
struct DataSourceStatusBar: View {
    let buffer: DataSourceResultBuffer
    var writeError: String? = nil
    /// False in a query tab that has not run anything: its buffer still waits
    /// for the first result.
    var isRunning = true
    /// The collection the buffer shows a part of, which says how to get the
    /// rest.
    var collection: CollectionTabState?

    /// Without a next page it was a search that names no size, for which the
    /// server chooses a small one.
    static func wayToTheOthers(_ stats: DataSourceStats, bundle: Bundle = berryModuleBundle) -> String {
        if stats.nextPageToken == nil {
            String(localized: "Not every item that matches is shown. Add \"size\" to the search to see more.", bundle: bundle)
        } else {
            String(localized: "Not every item that matches is shown. Narrow the query to see the others.", bundle: bundle)
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            WindowEnvironmentBadge()
            switch buffer.state {
            case .running where !isRunning:
                Text(L("Not run yet")).foregroundStyle(.secondary)
            case .running:
                ProgressView().controlSize(.small)
                Text(L("Running…"))
            case .complete:
                if let collection {
                    CollectionPagingStatus(state: collection)
                } else {
                    Text(L("\(buffer.itemCount) items"))
                    if let stats = buffer.stats, stats.isCutShort {
                        Label(L("More items left out"), systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                            .help(Self.wayToTheOthers(stats))
                    }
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
            if let collection, let progress = collection.comparisonBeforeDelete {
                ProgressView().controlSize(.small)
                Text(L("Comparing with the server: \(progress.compared) of \(progress.total)"))
                Button(L("Stop")) { collection.stopComparing() }
                    .buttonStyle(.link)
                    .accessibilityHint(L("Stops before anything is deleted."))
            }
            if collection?.wasDeleteStopped == true {
                Text(L("Stopped. Nothing was deleted.")).foregroundStyle(.secondary)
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

/// How much of a collection is on screen, and the way to the rest of it.
struct CollectionPagingStatus: View {
    let state: CollectionTabState

    static func text(loaded: Int, hasMore: Bool, total: Int64?, bundle: Bundle = berryModuleBundle) -> String {
        guard hasMore else { return String(localized: "All \(loaded) loaded", bundle: bundle) }
        // The number is what the server believes, so it can be too small.
        guard let total, total > loaded else { return String(localized: "\(loaded) loaded, there are more", bundle: bundle) }
        return String(localized: "\(loaded) of about \(Int(total)) loaded", bundle: bundle)
    }

    var body: some View {
        Text(Self.text(loaded: state.buffer.itemCount, hasMore: state.hasMore, total: state.estimatedCount))
        switch state.buffer.page {
        case .none:
            if state.hasMore {
                Button(L("Load More")) { state.loadMore() }.buttonStyle(.link)
            }
        case .loading:
            ProgressView().controlSize(.small)
            Text(L("Loading…"))
        case .stopped:
            Text(L("Stopped"))
            retryButton
        case .failed(let failure, _):
            Label(failure.message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(StatusMark.failed.color)
                .lineLimit(1)
                .textSelection(.enabled)
                .help(failure.message)
            retryButton
        }
    }

    private var retryButton: some View {
        Button(L("Try Again")) { state.retryPage() }.buttonStyle(.link)
    }
}
