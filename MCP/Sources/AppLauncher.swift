import AppKit
import BerryAppGroup
import Foundation

/// Opens the app around the helper without bringing it forward, and waits
/// for its relay to accept connections.
enum AppLauncher {
    /// How long the helper waits for a launched app's relay before it
    /// answers with the status tool. The host is waiting for its answer to
    /// `initialize` meanwhile, so the wait is kept short; an app slower than
    /// this is reported as not running.
    static let launchTimeout: Duration = .seconds(10)

    /// Opens `app` for an agent and returns a connection to `socketPath`
    /// once the app listens there, or nil when it did not within
    /// `launchTimeout` or could not be opened. Exits at once when a signal
    /// arrives meanwhile.
    static func launch(_ app: URL, files: MCPRelayFiles, socketPath: String, shutdown: HelperShutdown) -> Int32? {
        // The app reads this request at launch and opens no window for it.
        try? MCPBackgroundLaunch.request(at: files.backgroundLaunchRequest)
        let failed = Flag()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        // The host gets the reason. A message of the system would come up in
        // front of a person who opened nothing, and AppKit does not report
        // the error before it is dismissed.
        configuration.promptsUserIfNeeded = false
        NSWorkspace.shared.openApplication(at: app, configuration: configuration) { _, error in
            if let error {
                HelperBundle.diagnose("cannot open BerryDB (\(error.localizedDescription))")
                failed.set()
            }
        }
        // A request left behind would make the next launch by the user,
        // within the marker's lifetime, open without a window too.
        let withdraw = { try? FileManager.default.removeItem(at: files.backgroundLaunchRequest) }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: launchTimeout)
        while clock.now < deadline {
            if shutdown.isRequested {
                withdraw()
                exit(0)
            }
            if failed.isSet {
                withdraw()
                return nil
            }
            if let descriptor = RelayConnection.connect(to: socketPath) { return descriptor }
            Thread.sleep(forTimeInterval: 0.2)
        }
        withdraw()
        return nil
    }
}
