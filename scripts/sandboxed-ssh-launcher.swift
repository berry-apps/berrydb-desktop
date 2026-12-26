// The sandboxed parent scripts/check-sandboxed-ssh.sh builds to start the
// signed berrydb-ssh-supervisor, which traps at launch unless a sandboxed
// process starts it (com.apple.security.inherit). It runs as the app runs
// the supervisor for a tunnel: the configuration in a new folder of the
// sandbox's temporary folder, readable by this user only; the supervisor
// started in that folder with the variables SupervisorProcess.start gives
// it; the supervisor beside it in Contents/Helpers of its own bundle, as in
// the app. On macOS 27.3 a sandboxed probe started a program in its own
// folder and was denied process-exec of one in a sibling folder.
//
// Usage: launcher <alias> < config
// Exits with the supervisor's status, 128 plus the signal that ended it,
// or 1 when it could not start it.
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("sandboxed-ssh-launcher: \(message)\n".utf8))
    exit(1)
}

let arguments = CommandLine.arguments
guard arguments.count == 2 else { fail("usage: launcher <alias> < config") }

// NSHomeDirectory() is the container's Data folder only inside the sandbox.
let home = NSHomeDirectory()
guard home.contains("/Library/Containers/") else { fail("not in the App Sandbox: home is \(home)") }
FileHandle.standardError.write(Data("sandboxed-ssh-launcher: in the App Sandbox, container \(home)\n".utf8))

let config = FileHandle.standardInput.readDataToEndOfFile()
let temporary = NSTemporaryDirectory()
var template = Array((temporary as NSString).appendingPathComponent("bs-check-XXXXXX").utf8CString)
guard let created = mkdtemp(&template) else { fail("cannot create a folder in \(temporary)") }
let folder = String(cString: created)

let path = (folder as NSString).appendingPathComponent("config")
let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
guard descriptor >= 0 else { fail("cannot write \(path): \(String(cString: strerror(errno)))") }
let written = config.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
close(descriptor)
guard written == config.count else { fail("cannot write \(path)") }

let supervisor = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/berrydb-ssh-supervisor")
let process = Process()
process.executableURL = supervisor
process.arguments = ["check", "--alias", arguments[1]]
process.currentDirectoryURL = URL(fileURLWithPath: folder)
process.environment = ["PATH": "/usr/bin:/bin", "SHELL": "/bin/sh", "HOME": home, "TMPDIR": temporary]
do {
    try process.run()
} catch {
    fail("cannot start \(supervisor.path): \(error)")
}
process.waitUntilExit()
if process.terminationReason == .uncaughtSignal {
    FileHandle.standardError.write(
        Data("sandboxed-ssh-launcher: the supervisor ended on signal \(process.terminationStatus)\n".utf8))
    try? FileManager.default.removeItem(atPath: folder)
    exit(128 + process.terminationStatus)
}
try? FileManager.default.removeItem(atPath: folder)
exit(process.terminationStatus)
