import BerryCore
import BerryUI
import Testing
@testable import BerryAppShell

struct WritePrompterInstallTests {
    /// The app's composition root is the only place the NSAlert-based
    /// prompter is installed; without it every write that needs a
    /// confirmation is refused on production and runs unasked elsewhere. The
    /// installer is injected so this test never puts a real modal alert into
    /// the process-wide slot every other suite in the same test process reads.
    @Test func appCompositionInstallsTheAlertPrompter() {
        var installed: [any WritePrompter] = []

        BerryDBAppComposition.installWritePrompter { installed.append($0) }

        #expect(installed.count == 1)
        #expect(installed.first is AlertWritePrompter)
    }

    /// Without it no write runs on a connection that needs the owner of the
    /// Mac. The installer is injected, so that no test asks macOS.
    @Test func appCompositionInstallsTheSystemsOwnerCheck() {
        var installed: [any OwnerCheck] = []

        BerryDBAppComposition.installOwnerCheck { installed.append($0) }

        #expect(installed.count == 1)
        #expect(installed.first is SystemOwnerCheck)
    }
}
