import Testing

@testable import BerryUI

/// White space typed or pasted around the SSH user name is dropped when
/// the profile is saved: ssh would send it to the server as part of the
/// name. White space inside, as in a Windows display name, is kept.
@Suite("Connection sheet SSH user name")
struct ConnectionSheetSSHUsernameTests {
    @Test(arguments: [
        ("deploy", "deploy"), (" deploy", "deploy"), ("deploy ", "deploy"), ("\tdeploy\n", "deploy"),
        ("\u{A0}deploy\u{A0}", "deploy"), (" first last ", "first last"), ("CORP\\alice ", "CORP\\alice"),
        ("   ", ""), ("", ""),
    ])
    func theSavedNameHasNoWhiteSpaceAroundIt(typed: String, saved: String) {
        #expect(ConnectionSheet.savedSSHUsername(typed) == saved)
    }
}
