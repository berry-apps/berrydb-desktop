import BerryCore
import BerryDriverKit

extension WorkspaceViewModel {
    /// The sheet that changes what `account` may do, nil where the engine has
    /// no such change.
    func accessChange(
        of account: AccountInfo, in listing: AccountListing, presenter: (any WritePrompter)? = QueryService.writePrompter
    ) -> AccessChangeModel? {
        guard let session = session?.requiring(database: listedDatabase), session.dialect is any AccessChanging else { return nil }
        let directory = AccountDirectory(connections: accountConnections)
        return AccessChangeModel(accountText: account.name.text, database: session.requiredDatabase ?? session.config.database) {
            guard let planner = try await directory.accessChanges(of: account, in: listing, on: session) else {
                throw DriverError.unsupported(L("The access of this account cannot be changed here."))
            }
            return planner
        } send: { change in
            try await change.apply(on: session, presenter: presenter)
        }
    }
}
