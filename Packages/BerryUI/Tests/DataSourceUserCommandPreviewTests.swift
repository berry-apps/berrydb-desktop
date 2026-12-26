import BerryDataSourceKit
import Testing

@testable import BerryUI

@Suite("Data source user command preview")
struct DataSourceUserCommandPreviewTests {
    /// The preview is not given the password, so nothing typed into the
    /// sheet can reach it.
    @Test func passwordIsMasked() {
        let preview = DataSourceUserCommandPreview.render(username: "ann", roles: ["read"])
        #expect(preview.contains(#"pwd: "\#(DataSourceUserCommandPreview.maskedPassword)""#))
    }

    /// A plain role name would be read as a role of the database that keeps
    /// the account.
    @Test func accountsKeptElsewhereNameBothDatabases() {
        let scope = DataSourceAccountScope(accounts: "admin", roles: "shop")
        #expect(
            DataSourceUserCommandPreview.render(username: "ann", roles: ["read"], scope: scope)
                == #"db.getSiblingDB("admin").createUser({user: "ann", pwd: "********", roles: [{role: "read", db: "shop"}]})"#
        )
        #expect(DataSourceUserCommandPreview.renderDrop(username: "ann", scope: scope) == #"db.getSiblingDB("admin").dropUser("ann")"#)
    }
}
