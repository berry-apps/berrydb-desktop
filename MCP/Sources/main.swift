import BerryAppGroup
import Dispatch
import Foundation

// The helper relays a host's MCP session to the app, which serves it over a
// Unix socket in the application group container. Standard output belongs
// to the session from the first byte; every diagnostic goes to standard
// error.

// A write to standard output after the host closed it fails with EPIPE
// instead of ending the process with SIGPIPE.
signal(SIGPIPE, SIG_IGN)

// A host ends a session by closing standard input or by sending SIGINT or
// SIGTERM. Handled, either signal stops what the helper serves and the
// process exits 0, as on end of input. The handlers are installed first so
// a signal during startup is handled too, and applied once serving begins.
let shutdown = HelperShutdown()
let signalSources = shutdown.handle([SIGINT, SIGTERM])

let arguments: HelperArguments
do {
    arguments = try HelperArguments.parse(Array(CommandLine.arguments.dropFirst()))
} catch {
    HelperBundle.diagnose("\(error)")
    exit(2)
}

// The settings and the launch request live beside the socket, so a socket
// given on the command line brings its own.
let files = arguments.socketPath.map { MCPRelayFiles(folder: URL(fileURLWithPath: $0).deletingLastPathComponent()) }
    ?? MCPRelayFiles.standard()
let socketPath = arguments.socketPath ?? files.socket.path

var descriptor = RelayConnection.connect(to: socketPath)
let settings = MCPRelaySettings.load(from: files.settings)
// The app does not listen without an enabled project, so opening it would
// only make the host wait.
let hasProject = settings.hasEnabledProject != false
if descriptor == nil, hasProject, settings.launchAppInBackground,
   let app = HelperBundle.enclosingApp
{
    descriptor = AppLauncher.launch(app, files: files, socketPath: socketPath, shutdown: shutdown)
}

let unavailable: RelayUnavailable
if let descriptor {
    shutdown.serving { Darwin.shutdown(descriptor, SHUT_RDWR) }
    let line = RelayConnection.handshakeLine(
        cwd: HelperBundle.launchDirectory(
            environment: ProcessInfo.processInfo.environment, current: FileManager.default.currentDirectoryPath
        ),
        project: arguments.project,
        helperVersion: HelperBundle.serverVersion
    )
    switch RelayConnection.handshake(on: descriptor, line: line) {
    case let .success(leftover):
        RelayConnection.relay(socket: descriptor, leftover: leftover, shutdown: shutdown)
    case let .failure(reason):
        // A signal shut the socket down while the helper waited for the
        // answer. Otherwise the socket stays open until the process exits,
        // so the stop registered for it can never reach a reused descriptor.
        if shutdown.isRequested { exit(0) }
        unavailable = reason
    }
} else {
    unavailable = hasProject ? .notRunning : .noEnabledProject
}

HelperBundle.diagnose(StatusServer.message(unavailable))
Task {
    await StatusServer.run(unavailable, shutdown: shutdown)
}
dispatchMain()
