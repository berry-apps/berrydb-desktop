import BerryDriverKit
import Testing

@testable import BerryCore

@Suite("Settings a restore puts back")
struct RestoredSettingsTests {
    private func pending(after statements: [String]) -> [String] {
        var settings = RestoredSettings(settings: .init(saving: "SAVE", puttingBack: ["BACK 1", "BACK 2"]))
        for sql in statements { settings.didRun(sql) }
        return settings.pending
    }

    @Test func onlyWhatTheFileChangedAndLeft() {
        #expect(pending(after: ["CREATE TABLE t (a int)"]) == [])
        #expect(pending(after: ["-- BerryDB backup\nSAVE", "CHANGE"]) == ["BACK 1", "BACK 2"])
        #expect(pending(after: ["SAVE", "BACK 1"]) == ["BACK 1", "BACK 2"])
        #expect(pending(after: ["SAVE", "BACK 1", "BACK 2"]) == [])
    }

    @Test func identityInsertIsTurnedOff() {
        let on = "-- Data: t\nSET IDENTITY_INSERT [dbo].[t] ON"
        #expect(pending(after: [on]) == ["SET IDENTITY_INSERT [dbo].[t] OFF"])
        #expect(pending(after: [on, "SET IDENTITY_INSERT [dbo].[t] OFF"]) == [])
    }
}
