import BerryCore
import BerryDriverKit

extension LoginDatabasesSource {
    /// `session` is the one the person works on, whatever database it is in:
    /// each statement names its database itself.
    init(
        _ dialect: any LoginMapping, _ listing: AccountListing, _ directory: AccountDirectory, on session: Session,
        presenter: (any WritePrompter)? = QueryService.writePrompter
    ) {
        self.init(
            dialect: dialect, scope: listing.scope,
            databases: { try await directory.databases(of: $0, in: listing, on: session) },
            content: { try await directory.content(of: $0, for: $1, in: listing, on: session) },
            send: { try await $0.apply(on: session, presenter: presenter) }
        )
    }
}
