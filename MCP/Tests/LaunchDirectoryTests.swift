import BerryDBMCP
import Testing

/// The working directory the helper reports to the app. Under the App
/// Sandbox the helper's own working directory is its container, so the
/// directory its launcher exported in `PWD` is preferred when it is usable.
struct LaunchDirectoryTests {
    private let container = "/Users/someone/Library/Containers/dev.berrydb.mcp/Data"

    @Test func exportedDirectoryWinsOverTheProcessWorkingDirectory() {
        let directory = HelperBundle.launchDirectory(environment: ["PWD": "/work/shop"], current: container)
        #expect(directory == "/work/shop")
    }

    @Test func absentDirectoryFallsBackToTheProcessWorkingDirectory() {
        #expect(HelperBundle.launchDirectory(environment: [:], current: "/work/app") == "/work/app")
    }

    @Test(arguments: ["work/shop", "", "./shop", "~/shop"])
    func relativeDirectoryFallsBackToTheProcessWorkingDirectory(exported: String) {
        #expect(HelperBundle.launchDirectory(environment: ["PWD": exported], current: "/work/app") == "/work/app")
    }

    @Test func directoryWithANulFallsBackToTheProcessWorkingDirectory() {
        let directory = HelperBundle.launchDirectory(environment: ["PWD": "/work/sh\u{0}op"], current: "/work/app")
        #expect(directory == "/work/app")
    }
}
