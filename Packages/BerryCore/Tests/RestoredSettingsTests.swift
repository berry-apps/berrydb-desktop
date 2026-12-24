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

    /// What the file starts with is then what holds after it.
    @Test func theFirstStatementCanBeTheOneThatPutsBack() {
        var settings = RestoredSettings(settings: .init(saving: "SET A, B ON", puttingBack: ["SET A, B ON"]))
        #expect(settings.pending == [])
        for sql in ["-- BerryDB backup\nSET A, B ON", "SET B OFF"] { settings.didRun(sql) }
        #expect(settings.pending == ["SET A, B ON"])
    }

    @Test func identityInsertIsTurnedOff() {
        let on = "-- Data: t\nSET IDENTITY_INSERT [dbo].[t] ON"
        #expect(pending(after: [on]) == ["SET IDENTITY_INSERT [dbo].[t] OFF"])
        #expect(pending(after: [on, "SET IDENTITY_INSERT [dbo].[t] OFF"]) == [])
    }
}
