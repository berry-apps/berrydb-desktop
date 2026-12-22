import BerryDataSourceKit

/// Confirmation gate for a `DataSourceChangeSet` write. There is no
/// `QueryService`-style single funnel for `DataSourceConnection.write`:
/// `applyDataSourceWrite` on `WorkspaceViewModel` is that one path, and it
/// reads this swappable static (`WorkspaceViewModel.dataSourceWriteConfirmer`)
/// so tests can replace the real, test-blocking alert. `AlertWritePrompter`
/// is the app's implementation, shared with SQL writes.
public protocol DataSourceWriteConfirming: Sendable {
    func confirm(_ level: DataSourceDangerLevel, preview: String) async -> Bool
}
