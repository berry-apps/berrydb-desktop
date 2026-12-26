import AppKit
import BerryCore
import BerryDriverBootstrap
import BerryLicense
import BerryMCPRelay
import BerryUI
import SwiftUI

@main
struct BerryDBApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @ObservedObject private var agentLaunch = AgentLaunch.shared

    /// `nil` in the App Store build, where no updater exists: the About
    /// sheet hides its update row and the app menu has no update item.
    private var appStoreAwareCheckForUpdates: (() -> Void)? {
        #if APP_STORE
        return nil
        #else
        return { appDelegate.updater.checkForUpdates() }
        #endif
    }

    init() {
        DataDirectoryLaunch.migrate()
        BerryDBAppComposition.registerDrivers()
        BerryDBAppComposition.installWritePrompter()
        SSHKnownHostsAccess.install()
        SSHConfigAccess.install()
        BerryDBAppComposition.installOwnerCheck()
    }

    var body: some Scene {
        WindowGroup(id: WorkspaceView.windowID, for: DatabaseWorkspaceTarget.self) { $target in
            WorkspaceView(databaseTarget: $target, checkForUpdates: appStoreAwareCheckForUpdates)
                .frame(minWidth: WorkspaceView.minimumSize.width, minHeight: WorkspaceView.minimumSize.height)
                .onOpenURL { url in
                    if url.pathExtension.lowercased() == "sql" {
                        WorkspaceViewModel.pendingOpenURLs.append(url)
                        NotificationCenter.default.post(name: .berryDBOpenSQLFile, object: url)
                    }
                }
        }
        .handlesExternalEvents(matching: ["*"])
        // A launch for an agent opens no workspace window. Activating the
        // app afterwards, from the Dock or by opening it again, shows one.
        .defaultLaunchBehavior(agentLaunch.suppressesWindow ? .suppressed : .automatic)
 .windowToolbarStyle(.unifiedCompact) // shorter title bar
 // open with a generous default so content shows without
        // scrolling wherever the screen allows.
        .defaultSize(width: 1240, height: 800)
        .commands {
            // The full BerryDB menu bar: the app and Help menus, then
            // File/Query/Database/Intelligence/View, all keyboard-navigable.
            // The Sparkle update item is a no-op in dev and unsigned builds;
            // the real updater lights up in a signed release (see AppUpdater
            // and deploy/README.md).
            WorkspaceCommands(checkForUpdates: appStoreAwareCheckForUpdates)
        }

        Settings { SettingsWindowView() }

        // Opens from the Help menu, the Window menu and the About sheet, never
        // by itself: not in place of the workspace window that a launch for
        // an agent leaves out, and not because it was open at the last quit.
        Window(L("Acknowledgements"), id: AcknowledgementsView.windowID) {
            AcknowledgementsView()
        }
        // Wide enough for the 80 columns license texts are set in.
        .defaultSize(width: 900, height: 600)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        // Opens from the Query menu, never by itself.
        Window(L("Saved Plans"), id: SavedPlansView.windowID) {
            SavedPlansView()
        }
        .defaultSize(width: 1_100, height: 640)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

 // A tab moved into its own window (D1) — same document and
        // session as the main workspace.
        WindowGroup(id: "detached-tab", for: DetachedTabTarget.self) { $target in
            DetachedTabWindow(target: target)
        }
        .windowToolbarStyle(.unifiedCompact)
        .defaultSize(width: 900, height: 620)
    }
}

enum BerryDBAppComposition {
    @discardableResult
    static func registerDrivers(
        using registrar: BerryDriverRegistrar = .live
    ) -> BerryDriverRegistration {
        BerryDriverBootstrap.registerAll(using: registrar)
    }

    /// Installs the NSAlert-based prompter every SQL write that needs a
    /// confirmation passes through. Without it the write gate refuses those
    /// writes on production and lets them run elsewhere. It is process-wide
    /// state, so it is installed once per launch here rather than by
    /// `WorkspaceViewModel`'s initializer: test suites construct view models
    /// while other suites run `DELETE FROM t` with their own prompter
    /// installed, and an initializer that overwrote it put a real modal alert
    /// on the main thread of a test run with nobody to dismiss it.
    static func installWritePrompter(
        install: (any WritePrompter) -> Void = { QueryService.writePrompter = $0 }
    ) {
        install(AlertWritePrompter())
    }

    /// Installs the check behind connections whose writes need Touch ID or
    /// the password of the Mac. Without it those writes are refused.
    static func installOwnerCheck(install: (any OwnerCheck) -> Void = { OwnerAuthentication.install($0) }) {
        install(SystemOwnerCheck())
    }
}

/// When running dev via `swift run` (no app bundle), the process must promote
/// itself to a regular app to get a Dock icon and receive focus.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let updater: any UpdaterControlling = makeUpdater()
    #if !APP_STORE
    private let updaterAutoStart = UpdaterAutoStart()
    #endif
    /// Serves berrydb-mcp helpers; nil until it has started, and when it
    /// could not start.
    private var mcpRelay: MCPRelayServer?
    private var terminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        if AgentLaunch.shared.isRequested {
            DispatchQueue.main.async { AgentLaunch.shared.launchFinished() }
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }

        // A tunnel's ssh processes must not outlive the run that started
        // them. The kernel ends them when their supervisor dies; this ends
        // any an earlier run left where signals across runs are allowed,
        // which the App Sandbox does not allow. It can wait up to a second
        // for them to exit, so it runs off the main thread.
        Task.detached(priority: .utility) {
            SSHProcessCleanup.endProcessesLeftByEarlierRuns()
            // A run that was killed while a command-line client worked
            // could not remove the file the client read the connection's
            // password from. A normal quit removes it in
            // applicationWillTerminate.
            ClientPasswordFile.removeFilesLeftByEarlierRuns()
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: nil
        ) { _ in SSHProcessCleanup.macDidWake() }

        // macOS hands over what it recorded about a crash only to a listener
        // that is running. Nothing leaves the app.
        CrashReports.shared.start()

        // Binding the socket blocks, so it runs off the main thread. A
        // failure, such as another instance of the app already serving the
        // socket, is logged and the app runs without it.
        Task.detached { [weak self] in
            let relay = MCPRelayLaunch.start()
            await self?.relayStarted(relay)
        }

        // StoreKit delivers approved Ask to Buy purchases, purchases made
        // on another device and redeliveries through `Transaction.updates`
        // only to a listener that is running, so it starts at launch, and
        // purchases left unfinished by an earlier run are redeemed now.
        // https://developer.apple.com/documentation/storekit/transaction/updates
        #if APP_STORE
        let purchases = AppStorePurchases.shared
        purchases.startListening()
        Task { await purchases.redeemUnfinished() }
        #endif

        // The store installs the app into /Applications itself, so the
        // move-to-Applications prompt only applies to the direct download.
        // A launch for an agent shows no alert: nobody is looking at the app.
        #if !APP_STORE
        if !AgentLaunch.shared.isRequested {
            warnIfRunningFromAVolumeThatCanVanish()
        }
        #endif

        // Arms Sparkle's own background-check timer a few seconds from now
        // (see UpdaterAutoStart.delay) so update checks happen every launch,
        // not only when the user opens "Check for Updates…" — without
        // starting Sparkle in this same call, which is the collision with
        // the Gatekeeper quarantine re-scan that `startingUpdater: false`
        // exists to avoid.
        #if !APP_STORE
        updaterAutoStart.run(updater: updater)
        #endif

        #if DEBUG
        // Load the icon for local development (run.sh)
        if NSApp.applicationIconImage == nil {
            let fileURL = URL(fileURLWithPath: #filePath)
            let rootURL = fileURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let iconURL = rootURL.appendingPathComponent("icons/AppIcon.icns")
            let fallbackURL = rootURL.appendingPathComponent("deploy/AppIcon.icns")
            if let image = NSImage(contentsOf: iconURL) ?? NSImage(contentsOf: fallbackURL) {
                NSApp.applicationIconImage = image
            }
        }
        #endif
    }


    private nonisolated static func stop(_ relay: MCPRelayServer?) async {
        await relay?.stop()
    }

    private func relayStarted(_ relay: MCPRelayServer?) {
        // A quit that began while the relay was starting has already passed
        // the point where it stops the relay.
        if terminating {
            Task { await relay?.stop() }
        } else {
            mcpRelay = relay
        }
    }

    // MARK: - Running from a volume that can vanish

    /// Launched from the mounted .dmg, the app dies with SIGBUS the moment the
    /// image is ejected — see `InstallLocation` for why nothing can catch it.
    /// The only useful moment to say so is now, before there is unsaved work.
    private func warnIfRunningFromAVolumeThatCanVanish() {
        let bundleURL = Bundle.main.bundleURL
        let values = try? bundleURL.resourceValues(forKeys: [
            .volumeIsReadOnlyKey, .volumeIsRemovableKey,
        ])
        let location = InstallLocation.of(
            bundlePath: bundleURL.path,
            isRemovable: values?.volumeIsRemovable ?? false,
            isReadOnly: values?.volumeIsReadOnly ?? false)
        guard location.needsMoving else { return }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("Move BerryDB to Applications")
        alert.informativeText = switch location {
        case .diskImage:
            L("""
                BerryDB is running from the disk image it was downloaded in. \
                Ejecting that image quits the app immediately, without saving.

                Quit BerryDB, drag it into Applications in the Finder, and open it from there.
                """)
        case .translocated:
            L("""
                macOS is running BerryDB from a temporary read-only copy, which \
                happens the first time a downloaded app is opened outside \
                Applications. That copy can disappear at any time.

                Quit BerryDB, drag it into Applications in the Finder, and open it from there.
                """)
        default:
            L("""
                BerryDB is running from a volume that can be detached while it \
                is open. If that happens the app quits immediately, without saving.

                Quit BerryDB, drag it into Applications in the Finder, and open it from there.
                """)
        }
        alert.addButton(withTitle: L("Show in Finder"))
        alert.addButton(withTitle: L("Continue Anyway"))

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        openInstalledCopyOrShowInFinder(bundleURL)
    }

    /// The app cannot copy itself into /Applications: the App Sandbox lets an
    /// app write only to its containers and to the files the user chose
    /// (https://developer.apple.com/documentation/security/accessing-files-from-the-macos-app-sandbox).
    /// So the user drags it, in a Finder window that shows the app, next to
    /// one showing Applications.
    private func openInstalledCopyOrShowInFinder(_ source: URL) {
        let applications = URL(fileURLWithPath: "/Applications", isDirectory: true)
        let installed = applications.appendingPathComponent(source.lastPathComponent)

        // An installed copy already being there is the ordinary case: the user
        // installed it earlier and opened the disk image again by accident.
        // Launch what they already have.
        if FileManager.default.fileExists(atPath: installed.path) {
            NSWorkspace.shared.openApplication(
                at: installed, configuration: NSWorkspace.OpenConfiguration()
            ) { _, error in
                let opened = error == nil
                Task { @MainActor in
                    // Quitting when the installed copy did not open would
                    // leave the user with no running app at all.
                    if opened {
                        NSApp.terminate(nil)
                    } else {
                        NSWorkspace.shared.activateFileViewerSelecting([source])
                    }
                }
            }
            return
        }
        NSWorkspace.shared.open(applications)
        NSWorkspace.shared.activateFileViewerSelecting([source])
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !AgentLaunch.shared.isRequested
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        for filename in filenames {
            let url = URL(fileURLWithPath: filename)
            if url.pathExtension.lowercased() == "sql" {
                WorkspaceViewModel.pendingOpenURLs.append(url)
                NotificationCenter.default.post(name: .berryDBOpenSQLFile, object: url)
            }
        }
        sender.reply(toOpenOrPrint: .success)
    }

    /// `ConnectionManager.closeAll()` existed but nothing ever called it —
    /// every SQL-family session (Postgres/MySQL/SQLite/DynamoDB/SQL Server)
    /// relied entirely on the OS tearing down its socket/file descriptors on
    /// process exit. That's fine for a plain TCP connection, but SQLite in
    /// particular benefits from a real `sqlite3_close()` instead of the file
    /// just vanishing mid-WAL-checkpoint. `terminate()` waits for
    /// `applicationShouldTerminate` to return, so this actually runs before
    /// the process exits rather than racing it.
    ///
    /// Each workspace's schema harvest passes stop and their catalog and
    /// read-only connections, one of each per open session, close alongside.
    ///
    /// An AI turn still answering is stopped on the server too, which would
    /// otherwise go on charging for it until it noticed the closed connection.
    ///
    /// What runs is stopped before the connections close: a server runs a
    /// statement on after its client is gone, and a backup removes its
    /// unfinished file.
    ///
    /// Bounded by `WorkspaceViewModel.shutDown`: quitting must never hang when
    /// a connection takes long to close.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Disarm RelaunchWatchdog: this call proves the host actually
        // received and is acting on a real termination request (Cmd-Q, or
        // Sparkle's own install-and-relaunch signal succeeding), so any
        // pending "the relaunch handoff looks stuck" timer is now moot. See
        // AppUpdater.swift's RelaunchWatchdog doc comment.
        updater.cancelPendingRelaunchWatchdog()

        // Asked before anything is taken down, so that Cancel leaves the app
        // as it was.
        guard WorkspaceViewModel.mayQuit() else { return .terminateCancel }

        // Stopping the relay removes the socket file, so the next launch
        // binds without probing a leftover, and ends the helpers' sessions,
        // cancelling their live reads, within the same bound as the rest.
        terminating = true
        let relay = mcpRelay
        mcpRelay = nil

        Task {
            await WorkspaceViewModel.shutDown {
                async let relaySessions: Void = Self.stop(relay)
                async let turns: Void = AIPanelController.stopRunningTurns()
                _ = await (relaySessions, turns)
            }
            // The end of an AI answer the user has already read may still be
            // on its way to the store. Outside the bound above: it is a local
            // write of a few rows, and giving up on it would lose them.
            await AIPanelController.waitForTurnSaves()
            await AppRestart.openIfRequested()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// An import by a command-line client is not waited for, so the file
    /// the client reads the connection's password from is removed here.
    func applicationWillTerminate(_ notification: Notification) {
        ClientPasswordFile.removeFilesInUse()
    }
}
