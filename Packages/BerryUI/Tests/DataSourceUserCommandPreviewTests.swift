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
}
