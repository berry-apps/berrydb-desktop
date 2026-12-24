import SwiftUI

/// Status bar for a `DataSourceResultBuffer` (Mongo shell results, and
/// Task 14's Qdrant parity pass) — sibling of `BufferStatusBar` for the
/// NoSQL buffer type, reusing its `format(_:)` duration formatter so both
/// read identically instead of duplicating the logic.
struct DataSourceStatusBar: View {
    let buffer: DataSourceResultBuffer
    var showsProductionBadge = false
    var writeError: String? = nil

    var body: some View {
        HStack(spacing: 12) {
            if showsProductionBadge { ProductionBadge() }
            switch buffer.state {
            case .running:
                ProgressView().controlSize(.small)
                Text(L("Running…"))
            case .complete:
                Text(L("\(buffer.itemCount) items"))
                if buffer.stats?.isCutShort == true {
                    Label(L("More items left out"), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .help(L("Not every item that matches is shown. Narrow the query to see the others."))
                }
                if let stats = buffer.stats {
                    Text(BufferStatusBar.format(stats.duration)).foregroundStyle(.secondary)
                }
                if let missing = buffer.stats?.missing?.localizedDescription {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(missing).lineLimit(1).textSelection(.enabled).help(missing)
                }
            case .cancelled:
                Text(L("Cancelled — kept \(buffer.itemCount) received items"))
            case .failed(let message):
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                Text(message).lineLimit(1).textSelection(.enabled)
            }
            if let writeError {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                Text(writeError).lineLimit(1).textSelection(.enabled)
            }
            Spacer()
        }
        .font(.caption)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(.bar)
    }
}
