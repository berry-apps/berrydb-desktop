import BerryAppGroup
import BerryMCP
import BerryMCPRelay
import BerryStore
import CryptoKit
import Darwin
import Foundation
import Testing

@testable import BerryCredentials

/// The stdio contract of the built `berrydb-mcp` executable, run as a
/// subprocess the way a host runs it, against a relay this test process
/// serves on a temporary socket the way the app serves it. The helper is
/// pointed at that socket with `--socket-path`; the relay checks no
/// signature, as in a debug build.
///
/// Selection in every relayed session chooses no project: the store has no
/// projects, the projects it has tie for the only folder they match, or
/// `--project` names a project the store does not have. The relay's key
/// stores are in memory, so no test reads the Keychain.
@Suite(.serialized)
struct BerryMCPStdioTests {
    @Test
    func helperRelaysInitializeAndToolsList() async throws {
        let store = try TemporaryStore()
        defer { store.remove() }
        let relay = try TestRelay(store: store)
        defer { relay.remove() }
        let helper = try HelperProcess(arguments: relay.arguments, workingDirectory: store.directory)
        defer { helper.stop() }

        try helper.send(Self.initialize(id: 1, protocolVersion: "2025-11-25", client: "berrydb-tests"))
        let initialize = try await helper.response(id: 1)
        let result = try #require(initialize["result"] as? [String: Any])
        #expect(result["protocolVersion"] as? String == "2025-11-25")
        let serverInfo = result["serverInfo"] as? [String: Any]
        #expect(serverInfo?["name"] as? String == "berrydb-mcp")
        // The relay's server answered, not one inside the helper.
        #expect(serverInfo?["version"] as? String == TestRelay.version)

        try helper.send(["jsonrpc": "2.0", "method": "notifications/initialized"])
        try helper.send(["jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": [:]])
        #expect(try await Self.toolNames(helper.response(id: 2)) == ["berrydb_status"])

        try helper.send(Self.callStatus(id: 3))
        #expect(try await Self.statusReason(helper.response(id: 3)) == "no_matching_project")

        try helper.closeInput()
        let termination = try await helper.termination()
        #expect(termination.reason == .exit)
        #expect(termination.status == 0)
        try await helper.outputFinished()
        Self.expectOnlyJSONRPC(helper.stdout, messages: 3)
        #expect(helper.stderr.text.isEmpty)
    }

    @Test
    func codexInitializeShapeIsAccepted() async throws {
        let store = try TemporaryStore()
        defer { store.remove() }
        let relay = try TestRelay(store: store)
        defer { relay.remove() }
        let helper = try HelperProcess(arguments: relay.arguments, workingDirectory: store.directory)
        defer { helper.stop() }

        try helper.send(Self.codexInitialize(id: 1))
        let initialize = try await helper.response(id: 1)
        #expect((initialize["result"] as? [String: Any])?["protocolVersion"] as? String == "2025-06-18")

        try helper.send(["jsonrpc": "2.0", "method": "notifications/initialized"])
        try helper.send(["jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": [:]])
        #expect(try await Self.toolNames(helper.response(id: 2)) == ["berrydb_status"])

        try helper.send(Self.callStatus(id: 3))
        #expect(try await Self.statusReason(helper.response(id: 3)) == "no_matching_project")

        try helper.closeInput()
        #expect(try await helper.termination().status == 0)
        try await helper.outputFinished()
        Self.expectOnlyJSONRPC(helper.stdout, messages: 3)
    }

    @Test
    func serverDiscoverFallsBackToInitialize() async throws {
        let store = try TemporaryStore()
        defer { store.remove() }
        let relay = try TestRelay(store: store)
        defer { relay.remove() }
        let helper = try HelperProcess(arguments: relay.arguments, workingDirectory: store.directory)
        defer { helper.stop() }

        try helper.send(Self.serverDiscover(id: 1))
        let discovery = try await helper.response(id: 1)
        #expect((discovery["error"] as? [String: Any])?["code"] as? Int == -32601)

        try helper.send(
            Self.initialize(id: 2, protocolVersion: "2025-11-25", client: "antigravity-client", version: "v1.0.0")
        )
        let initialize = try await helper.response(id: 2)
        #expect((initialize["result"] as? [String: Any])?["protocolVersion"] as? String == "2025-11-25")

        try helper.send(["jsonrpc": "2.0", "method": "notifications/initialized"])
        try helper.send(["jsonrpc": "2.0", "id": 3, "method": "tools/list", "params": [:]])
        #expect(try await Self.toolNames(helper.response(id: 3)) == ["berrydb_status"])

        try helper.closeInput()
        #expect(try await helper.termination().status == 0)
        try await helper.outputFinished()
        Self.expectOnlyJSONRPC(helper.stdout, messages: 3)
    }

    /// A session that selects no project lists no live read tool and still
    /// ends cleanly when the host closes standard input.
    @Test
    func sessionWithoutProjectListsNoLiveReadToolAndExitsCleanly() async throws {
        let store = try TemporaryStore()
        defer { store.remove() }
        let relay = try TestRelay(store: store)
        defer { relay.remove() }
        let helper = try HelperProcess(arguments: relay.arguments, workingDirectory: store.directory)
        defer { helper.stop() }

        try helper.send(Self.initialize(id: 1, protocolVersion: "2025-11-25", client: "berrydb-tests"))
        _ = try await helper.response(id: 1)
        try helper.send(["jsonrpc": "2.0", "method": "notifications/initialized"])
        try helper.send(["jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": [:]])
        let names = try await Self.toolNames(helper.response(id: 2))
        #expect(!names.contains("berrydb_execute_read_query"))

        try helper.closeInput()
        let termination = try await helper.termination()
        #expect(termination.reason == .exit)
        #expect(termination.status == 0)
    }

    /// `--project` reaches the app's session through the handshake: a name
    /// no project has selects nothing, and an explicit project keeps the
    /// session from asking for the host's roots even though the host
    /// declared the capability.
    @Test
    func unknownProjectNameIsReportedWithoutAskingForRoots() async throws {
        let store = try TemporaryStore()
        defer { store.remove() }
        let relay = try TestRelay(store: store)
        defer { relay.remove() }
        let helper = try HelperProcess(
            arguments: relay.arguments + ["--project", "No Such Project"], workingDirectory: store.directory
        )
        defer { helper.stop() }

        try helper.send(
            Self.initialize(id: 1, protocolVersion: "2025-11-25", client: "berrydb-tests", capabilities: ["roots": [:]])
        )
        _ = try await helper.response(id: 1)
        try helper.send(["jsonrpc": "2.0", "method": "notifications/initialized"])
        try helper.send(Self.callStatus(id: 2))

        let next = try await helper.message("roots/list or JSON-RPC response 2") {
            $0["method"] as? String == "roots/list" || (($0["id"] as? Int) == 2 && $0["method"] == nil)
        }
        #expect(next["method"] as? String != "roots/list", "the host's roots were requested")
        let status = try await Self.status(helper.response(id: 2))
        #expect(status["reason"] as? String == "explicit_project_not_found")
        #expect(status["selected_by"] is NSNull)
        #expect(status["workspace"] is NSNull)
        try helper.send(["jsonrpc": "2.0", "id": 3, "method": "tools/list", "params": [:]])
        #expect(try await Self.toolNames(helper.response(id: 3)) == ["berrydb_status"])

        try helper.closeInput()
        #expect(try await helper.termination().status == 0)
        try await helper.outputFinished()
        Self.expectOnlyJSONRPC(helper.stdout, messages: 3)
    }

    /// A message far larger than one socket buffer crosses the relay intact
    /// in both directions: the SDK answers an unknown method with an error
    /// that repeats the method's name.
    @Test
    func largeMessagesCrossTheRelayIntact() async throws {
        let store = try TemporaryStore()
        defer { store.remove() }
        let relay = try TestRelay(store: store)
        defer { relay.remove() }
        let helper = try HelperProcess(arguments: relay.arguments, workingDirectory: relay.folder.url)
        defer { helper.stop() }

        try helper.send(Self.initialize(id: 1, protocolVersion: "2025-11-25", client: "berrydb-tests"))
        _ = try await helper.response(id: 1)
        try helper.send(["jsonrpc": "2.0", "method": "notifications/initialized"])
        let method = "large/" + String(repeating: "0123456789abcdef", count: 200 * 1024 / 16)
        try helper.send(["jsonrpc": "2.0", "id": 2, "method": method])
        let response = try await helper.response(id: 2)
        let message = try #require((response["error"] as? [String: Any])?["message"] as? String)
        #expect(message.contains(method))

        try helper.closeInput()
        #expect(try await helper.termination().status == 0)
    }

    /// The App Sandbox moves the helper's working directory into its
    /// container, so the directory the host exported in PWD is the one the
    /// app selects by.
    @Test
    func exportedWorkingDirectoryIsTheOneTheAppSelectsBy() async throws {
        let store = try TemporaryStore()
        defer { store.remove() }
        let workingDirectory = try store.folder("working")
        let exported = try store.folder("exported")
        let relay = try TestRelay(store: store)
        defer { relay.remove() }
        let helper = try HelperProcess(
            arguments: relay.arguments, workingDirectory: URL(fileURLWithPath: workingDirectory),
            exportedDirectory: exported
        )
        defer { helper.stop() }

        try helper.send(Self.callStatus(id: 1))
        let status = try await Self.status(helper.response(id: 1))
        #expect(status["reason"] as? String == "no_matching_project")
        #expect(status["workspace"] as? String == exported)

        try helper.closeInput()
        #expect(try await helper.termination().status == 0)
    }

    /// The helper's working directory reaches the app's session through the
    /// handshake. A request sent before `initialize` is answered from it,
    /// and that selection is not kept: once the host has initialized with
    /// the roots capability, its roots decide. The working directory matches
    /// no project, and the root is the folder of two projects, which tie
    /// there; the two outcomes differ, and neither verifies a project.
    @Test
    func selectionBeforeInitializeGivesWayToRoots() async throws {
        let store = try TemporaryStore()
        defer { store.remove() }
        let workingDirectory = try store.folder("working")
        let root = try store.folder("root")
        try store.addProjects(named: ["Alpha", "Beta"], sharingFolder: root)
        let rootURI = URL(fileURLWithPath: root, isDirectory: true).absoluteString
        let relay = try TestRelay(store: store)
        defer { relay.remove() }
        let helper = try HelperProcess(
            arguments: relay.arguments, workingDirectory: URL(fileURLWithPath: workingDirectory)
        )
        defer { helper.stop() }

        try helper.send(Self.callStatus(id: 1))
        let early = try await Self.status(helper.response(id: 1))
        #expect(early["reason"] as? String == "no_matching_project")
        #expect(early["workspace"] as? String == workingDirectory)

        try helper.send(
            Self.initialize(id: 2, protocolVersion: "2025-11-25", client: "berrydb-tests", capabilities: ["roots": [:]])
        )
        _ = try await helper.response(id: 2)
        try helper.send(["jsonrpc": "2.0", "method": "notifications/initialized"])
        try helper.send(Self.callStatus(id: 3))

        // A selection kept from the first request answers without asking for
        // roots, so whichever message comes first tells the two apart.
        let next = try await helper.message("roots/list or JSON-RPC response 3") {
            $0["method"] as? String == "roots/list" || (($0["id"] as? Int) == 3 && $0["method"] == nil)
        }
        #expect(next["method"] as? String == "roots/list", "the host's roots were never requested")
        if next["method"] as? String == "roots/list", let request = next["id"] {
            try helper.send(["jsonrpc": "2.0", "id": request, "result": ["roots": [["uri": rootURI, "name": "root"]]]])
        }
        let late = try await Self.status(helper.response(id: 3))
        #expect(late["reason"] as? String == "ambiguous_projects")
        #expect(late["workspace"] is NSNull)

        try helper.closeInput()
        #expect(try await helper.termination().status == 0)
        try await helper.outputFinished()
        Self.expectOnlyJSONRPC(helper.stdout, messages: 4)
    }

    /// Every tool call relayed through the helper lands in the audit file
    /// beside the store the session reads, tagged with the host's own name,
    /// and neither the arguments of a refused call nor where the store lives
    /// reaches the file. No project is selected, so the read is refused
    /// before its arguments are parsed.
    @Test
    func toolCallsAreAuditedBesideTheStoreWithoutTheQueryText() async throws {
        let store = try TemporaryStore()
        defer { store.remove() }
        let relay = try TestRelay(store: store)
        defer { relay.remove() }
        let helper = try HelperProcess(arguments: relay.arguments, workingDirectory: store.directory)
        defer { helper.stop() }

        try helper.send(Self.initialize(id: 1, protocolVersion: "2025-11-25", client: "stdio-canary"))
        _ = try await helper.response(id: 1)
        try helper.send(["jsonrpc": "2.0", "method": "notifications/initialized"])
        try helper.send(Self.callStatus(id: 2))
        _ = try await helper.response(id: 2)
        try helper.send([
            "jsonrpc": "2.0", "id": 3, "method": "tools/call",
            "params": [
                "name": "berrydb_execute_read_query",
                "arguments": [
                    "connection_id": UUID().uuidString,
                    "sql": "select 'CANARY_TEXT_7f3a' as c",
                    "parameters": ["PARAM_CANARY_19b2"],
                ],
            ],
        ])
        _ = try await helper.response(id: 3)

        try helper.closeInput()
        #expect(try await helper.termination().status == 0)
        await relay.stop()

        let auditURL = store.directory.appendingPathComponent("mcp-audit.jsonl")
        let records = MCPAuditLog.read(from: auditURL)
        #expect(records.map(\.tool) == ["berrydb_status", "berrydb_execute_read_query"])
        #expect(records.allSatisfy { $0.host == "stdio-canary" })
        #expect(records.allSatisfy { $0.digest == nil })
        let raw = try String(contentsOf: auditURL, encoding: .utf8)
        #expect(!raw.contains("CANARY_TEXT_7f3a"))
        #expect(!raw.contains("PARAM_CANARY_19b2"))
        #expect(!raw.contains(store.directory.path))
    }

    /// No app listens and the relay settings ask for no launch: the helper
    /// answers on its own with a single tool that says how to fix it, and
    /// any other tool a host remembered gets the same text as an error.
    @Test
    func appNotRunningAnswersWithStatusTool() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let helper = try HelperProcess(
            arguments: ["--socket-path", folder.socket.path], workingDirectory: folder.url
        )
        defer { helper.stop() }

        try helper.send(Self.initialize(id: 1, protocolVersion: "2025-11-25", client: "berrydb-tests"))
        let initialize = try await helper.response(id: 1)
        let serverInfo = (initialize["result"] as? [String: Any])?["serverInfo"] as? [String: Any]
        #expect(serverInfo?["name"] as? String == "berrydb-mcp")
        try helper.send(["jsonrpc": "2.0", "method": "notifications/initialized"])
        try helper.send(["jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": [:]])
        #expect(try await Self.toolNames(helper.response(id: 2)) == ["berrydb_status"])

        try helper.send(Self.callStatus(id: 3))
        let status = try await helper.response(id: 3)
        #expect(try Self.statusReason(status) == "app_not_running")
        #expect(try Self.text(status) == Self.notRunningText)

        try helper.send([
            "jsonrpc": "2.0", "id": 4, "method": "tools/call",
            "params": ["name": "berrydb_list_connections", "arguments": [:]],
        ])
        let other = try #require(try await helper.response(id: 4)["result"] as? [String: Any])
        #expect(other["isError"] as? Bool == true)

        try helper.closeInput()
        let termination = try await helper.termination()
        #expect(termination.reason == .exit)
        #expect(termination.status == 0)
        try await helper.outputFinished()
        Self.expectOnlyJSONRPC(helper.stdout, messages: 4)
        #expect(helper.stderr.text == "berrydb-mcp: \(Self.notRunningText)\n")
        // Nothing is left in the folder: no socket, no launch request.
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.path).isEmpty)
    }

    /// The Codex `initialize` shape must also decode when the helper answers
    /// on its own, since that is exactly when the app is closed.
    @Test
    func codexInitializeShapeIsAcceptedWhileTheAppIsClosed() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let helper = try HelperProcess(
            arguments: ["--socket-path", folder.socket.path], workingDirectory: folder.url
        )
        defer { helper.stop() }

        try helper.send(Self.codexInitialize(id: 1))
        let initialize = try await helper.response(id: 1)
        #expect((initialize["result"] as? [String: Any])?["protocolVersion"] as? String == "2025-06-18")

        try helper.closeInput()
        #expect(try await helper.termination().status == 0)
    }

    /// The app wrote that no project is enabled, so it does not listen: the
    /// helper says that at once, also when it may open the app.
    @Test
    func withoutAnEnabledProjectTheHelperSaysSo() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let files = MCPRelayFiles(folder: folder.url)
        try MCPRelaySettings(launchAppInBackground: true, hasEnabledProject: false).save(to: files.settings)
        let helper = try HelperProcess(
            arguments: ["--socket-path", folder.socket.path], workingDirectory: folder.url
        )
        defer { helper.stop() }

        try helper.send(Self.initialize(id: 1, protocolVersion: "2025-11-25", client: "berrydb-tests"))
        _ = try await helper.response(id: 1)
        try helper.send(["jsonrpc": "2.0", "method": "notifications/initialized"])
        try helper.send(Self.callStatus(id: 2))
        let status = try await helper.response(id: 2)
        #expect(try Self.statusReason(status) == "no_enabled_project")

        try helper.closeInput()
        #expect(try await helper.termination().status == 0)
        #expect(!FileManager.default.fileExists(atPath: files.backgroundLaunchRequest.path))
    }

    /// A helper outside an app bundle, such as this test's, has no app to
    /// open: with the setting on it still answers with the status tool, and
    /// never writes the launch request the app would read.
    @Test
    func backgroundLaunchIsSkippedOutsideAnApp() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let files = MCPRelayFiles(folder: folder.url)
        try MCPRelaySettings(launchAppInBackground: true).save(to: files.settings)
        let helper = try HelperProcess(
            arguments: ["--socket-path", folder.socket.path], workingDirectory: folder.url
        )
        defer { helper.stop() }

        try helper.send(Self.callStatus(id: 1))
        #expect(try await Self.statusReason(helper.response(id: 1)) == "app_not_running")
        #expect(!FileManager.default.fileExists(atPath: files.backgroundLaunchRequest.path))

        try helper.closeInput()
        #expect(try await helper.termination().status == 0)
    }

    /// A helper inside an app that cannot be opened answers with the status
    /// tool and withdraws its launch request, so the user's next launch of
    /// the app within the request's lifetime still opens a window.
    @Test
    func launchRequestIsWithdrawnWhenTheAppCannotOpen() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let files = MCPRelayFiles(folder: folder.url)
        try MCPRelaySettings(launchAppInBackground: true).save(to: files.settings)
        // An app folder with no Info.plist and no executable, which Launch
        // Services refuses to open.
        let helpers = folder.url.appendingPathComponent("Broken.app/Contents/Helpers", isDirectory: true)
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        let copy = helpers.appendingPathComponent("berrydb-mcp")
        try FileManager.default.copyItem(at: HelperProcess.executableURL(), to: copy)
        let helper = try HelperProcess(
            arguments: ["--socket-path", folder.socket.path], workingDirectory: folder.url, executable: copy
        )
        defer { helper.stop() }

        try helper.send(Self.callStatus(id: 1))
        #expect(try await Self.statusReason(helper.response(id: 1)) == "app_not_running")
        #expect(!FileManager.default.fileExists(atPath: files.backgroundLaunchRequest.path))

        try helper.closeInput()
        #expect(try await helper.termination().status == 0)
    }

    @Test
    func unknownArgumentExitsTwo() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let helper = try HelperProcess(arguments: ["--verbose"], workingDirectory: folder.url)
        defer { helper.stop() }

        let termination = try await helper.termination()
        try await helper.outputFinished()

        #expect(termination.reason == .exit)
        #expect(termination.status == 2)
        #expect(helper.stdout.lines.isEmpty)
        #expect(helper.stdout.unterminated.isEmpty)
        #expect(helper.stderr.text == "berrydb-mcp: unknown argument '--verbose'\n")
    }

    @Test
    func rejectedSocketPathArgumentStaysOffStderr() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let helper = try HelperProcess(
            arguments: ["--socket-path=\(folder.socket.path)"], workingDirectory: folder.url
        )
        defer { helper.stop() }

        let termination = try await helper.termination()
        try await helper.outputFinished()

        #expect(termination.reason == .exit)
        #expect(termination.status == 2)
        #expect(helper.stdout.lines.isEmpty)
        #expect(helper.stderr.text == "berrydb-mcp: unknown argument '--socket-path='\n")
        #expect(!helper.stderr.text.contains(folder.url.path))
    }

    /// The app refuses the session, here because it cannot open its store:
    /// the helper says so on standard error and answers with the status
    /// tool, carrying the app's reason.
    @Test
    func sessionRefusalIsReported() async throws {
        let store = try TemporaryStore()
        defer { store.remove() }
        let relay = try TestRelay(store: store) { _ in throw CocoaError(.fileReadCorruptFile) }
        defer { relay.remove() }
        let helper = try HelperProcess(arguments: relay.arguments, workingDirectory: store.directory)
        defer { helper.stop() }

        try helper.send(Self.initialize(id: 1, protocolVersion: "2025-11-25", client: "berrydb-tests"))
        let serverInfo = (try await helper.response(id: 1)["result"] as? [String: Any])?["serverInfo"]
        #expect((serverInfo as? [String: Any])?["version"] as? String != TestRelay.version)
        try helper.send(Self.callStatus(id: 2))
        let status = try await helper.response(id: 2)
        #expect(try Self.statusReason(status) == "session_refused")
        let expected = "BerryDB refused the session: the session could not start."
        #expect(try Self.text(status) == expected)

        try helper.closeInput()
        #expect(try await helper.termination().status == 0)
        try await helper.outputFinished()
        #expect(helper.stderr.text == "berrydb-mcp: \(expected)\n")
        Self.expectOnlyJSONRPC(helper.stdout, messages: 2)
    }

    /// An app speaking another relay version answers with a version the
    /// helper does not know. The helper names the mismatch instead of
    /// relaying bytes neither side would understand.
    @Test
    func versionMismatchIsReported() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let fake = try FakeRelay(
            path: folder.socket.path, reply: #"{"relay":2,"ok":false,"error":"unsupported relay version 1"}"#
        )
        defer { fake.close() }
        let helper = try HelperProcess(
            arguments: ["--socket-path", folder.socket.path], workingDirectory: folder.url
        )
        defer { helper.stop() }

        try helper.send(Self.callStatus(id: 1))
        let status = try await helper.response(id: 1)
        #expect(try Self.statusReason(status) == "relay_version_mismatch")
        let text = try #require(try Self.text(status))
        #expect(text.contains("unsupported relay version 1"))
        #expect(text.contains("Quit BerryDB and open it again"))

        try helper.closeInput()
        #expect(try await helper.termination().status == 0)
        try await helper.outputFinished()
        #expect(helper.stderr.text == "berrydb-mcp: \(text)\n")
        // The handshake the app saw is the relay's first version.
        let handshake = try #require(fake.handshake)
        #expect(handshake["relay"] as? Int == 1)
        #expect(handshake["project"] is NSNull)
        #expect((handshake["cwd"] as? String)?.hasPrefix("/") == true)
    }

    /// A relay whose signature check refuses the helper closes the
    /// connection without a reply, which the helper reports instead of
    /// exiting without a word.
    @Test
    func peerRejectionIsReported() async throws {
        let store = try TemporaryStore()
        defer { store.remove() }
        let relay = try TestRelay(store: store, peerRequirement: #"identifier "dev.berrydb.not-this-helper""#)
        defer { relay.remove() }
        let helper = try HelperProcess(arguments: relay.arguments, workingDirectory: store.directory)
        defer { helper.stop() }

        try helper.send(Self.callStatus(id: 1))
        #expect(try await Self.statusReason(helper.response(id: 1)) == "app_did_not_answer")

        try helper.closeInput()
        #expect(try await helper.termination().status == 0)
        try await helper.outputFinished()
        #expect(helper.stderr.text.hasPrefix("berrydb-mcp: BerryDB closed the connection without answering."))
    }

    /// The exit must be the handler's clean exit: the default action of
    /// either signal would end the process with `.uncaughtSignal`.
    @Test(arguments: [SIGTERM, SIGINT])
    func signalStopsCleanly(signal: Int32) async throws {
        let store = try TemporaryStore()
        defer { store.remove() }
        let relay = try TestRelay(store: store)
        defer { relay.remove() }
        let helper = try HelperProcess(arguments: relay.arguments, workingDirectory: store.directory)
        defer { helper.stop() }

        try helper.send(Self.initialize(id: 1, protocolVersion: "2025-11-25", client: "berrydb-tests"))
        _ = try await helper.response(id: 1)
        try await helper.ignoring(signal)
        helper.send(signal: signal)

        let termination = try await helper.termination()
        #expect(termination.reason == .exit)
        #expect(termination.status == 0)
    }

    /// A signal that arrives while the helper still waits for the app's
    /// answer to its handshake ends it cleanly. The app here accepts the
    /// connection and never answers, so the signal deterministically arrives
    /// before relaying starts.
    @Test
    func signalBeforeServingStopsCleanly() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let fake = try FakeRelay(path: folder.socket.path, reply: nil)
        defer { fake.close() }
        let helper = try HelperProcess(
            arguments: ["--socket-path", folder.socket.path], workingDirectory: folder.url
        )
        defer { helper.stop() }

        try await fake.handshakeReceived()
        try await helper.ignoring(SIGTERM)
        helper.send(signal: SIGTERM)

        let termination = try await helper.termination()
        try await helper.outputFinished()
        #expect(termination.reason == .exit)
        #expect(termination.status == 0)
        #expect(helper.stdout.lines.isEmpty)
    }

    /// The app quitting ends its sessions; the helper then exits instead of
    /// holding the host's session open with nothing behind it.
    @Test
    func helperExitsWhenTheAppClosesTheSocket() async throws {
        let store = try TemporaryStore()
        defer { store.remove() }
        let relay = try TestRelay(store: store)
        defer { relay.remove() }
        let helper = try HelperProcess(arguments: relay.arguments, workingDirectory: store.directory)
        defer { helper.stop() }

        try helper.send(Self.initialize(id: 1, protocolVersion: "2025-11-25", client: "berrydb-tests"))
        _ = try await helper.response(id: 1)

        await relay.stop()

        let termination = try await helper.termination()
        #expect(termination.reason == .exit)
        #expect(termination.status == 0)
        try await helper.outputFinished()
        #expect(helper.stderr.text == "berrydb-mcp: BerryDB ended the session.\n")
    }

    // MARK: Messages

    private static let notRunningText =
        "BerryDB is not running. Open BerryDB, or turn on 'Start BerryDB in the background for AI tools' in Settings → AI Agents."

    private static func initialize(
        id: Int, protocolVersion: String, client: String, version: String = "1.0",
        capabilities: [String: Any] = [:]
    ) -> [String: Any] {
        [
            "jsonrpc": "2.0", "id": id, "method": "initialize",
            "params": [
                "protocolVersion": protocolVersion,
                "capabilities": capabilities,
                "clientInfo": ["name": client, "version": version],
            ],
        ]
    }

    /// Captured from Codex 0.154.0: the object-valued experimental entry
    /// does not decode in the pinned SDK unless the transport drops it.
    private static func codexInitialize(id: Int) -> [String: Any] {
        [
            "jsonrpc": "2.0", "id": id, "method": "initialize",
            "params": [
                "protocolVersion": "2025-06-18",
                "capabilities": [
                    "experimental": ["codex/auth-change": [:]],
                    "elicitation": ["form": [:], "url": [:]],
                ],
                "clientInfo": ["name": "codex-mcp-client", "version": "0.154.0"],
            ],
        ]
    }

    /// Captured from Antigravity CLI 1.2.11, which probes with the
    /// 2026-07-28 `server/discover` request and falls back to initialize
    /// only on Method not found.
    private static func serverDiscover(id: Int) -> [String: Any] {
        [
            "jsonrpc": "2.0", "id": id, "method": "server/discover",
            "params": [
                "_meta": [
                    "io.modelcontextprotocol/clientCapabilities": [
                        "elicitation": ["form": [:], "url": [:]],
                        "roots": ["listChanged": true],
                    ],
                    "io.modelcontextprotocol/clientInfo": [
                        "name": "antigravity-client", "version": "v1.0.0",
                    ],
                    "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                ],
            ],
        ]
    }

    private static func callStatus(id: Int) -> [String: Any] {
        [
            "jsonrpc": "2.0", "id": id, "method": "tools/call",
            "params": ["name": "berrydb_status", "arguments": [:]],
        ]
    }

    private static func toolNames(_ response: [String: Any]) throws -> [String] {
        let result = try #require(response["result"] as? [String: Any])
        let tools = try #require(result["tools"] as? [[String: Any]])
        return tools.compactMap { $0["name"] as? String }
    }

    private static func statusReason(_ response: [String: Any]) throws -> String? {
        try status(response)["reason"] as? String
    }

    /// The structured result of a `berrydb_status` call.
    private static func status(_ response: [String: Any]) throws -> [String: Any] {
        let result = try #require(response["result"] as? [String: Any])
        #expect(result["isError"] as? Bool != true)
        return try #require(result["structuredContent"] as? [String: Any])
    }

    /// The first text content of a tool result.
    private static func text(_ response: [String: Any]) throws -> String? {
        let result = try #require(response["result"] as? [String: Any])
        let content = try #require(result["content"] as? [[String: Any]])
        return content.first?["text"] as? String
    }

    /// Every stdout line is one JSON-RPC 2.0 object, the last line is
    /// terminated, and the helper wrote exactly `messages` of them.
    private static func expectOnlyJSONRPC(_ stdout: LineRecorder, messages: Int) {
        let lines = stdout.lines
        #expect(lines.count == messages)
        for line in lines {
            let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any]
            #expect(object?["jsonrpc"] as? String == "2.0", "not a JSON-RPC line: \(String(decoding: line, as: UTF8.self))")
        }
        #expect(stdout.unterminated.isEmpty)
    }
}

/// A folder under `/tmp` with a short name: a socket path must fit in
/// `sockaddr_un.sun_path` (104 bytes), and the per-user temporary directory
/// alone takes about half of it.
struct ShortFolder {
    let url: URL

    init() throws {
        let name = "bdm-" + UUID().uuidString.prefix(8)
        url = URL(fileURLWithPath: "/tmp", isDirectory: true).appendingPathComponent(String(name), isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    var socket: URL { url.appendingPathComponent("mcp.sock") }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}

/// The app's relay, served in the test process over `store` the way the app
/// composes each session, on a socket in a short folder of its own.
final class TestRelay: Sendable {
    static let version = "relay-test"

    let folder: ShortFolder
    private let server: MCPRelayServer

    init(
        store: TemporaryStore, peerRequirement: String? = nil,
        makeSession: MCPRelayServer.MakeSession? = nil
    ) throws {
        folder = try ShortFolder()
        let path = store.path
        let accessKeys = MCPAccessKeyStore(read: { nil }, write: { _ in false })
        let auditKeys = MCPAuditKeyStore(read: { nil }, write: { _ in false })
        server = try MCPRelayServer.start(
            socketURL: folder.socket, peerRequirement: peerRequirement, peerTeamIdentifier: nil,
            makeSession: makeSession ?? { handshake in
                let opened = try BerryStore.openReadOnly(path: path)
                return MCPRelaySessionComposition.session(
                    store: opened, storePath: path, metadata: MCPMetadataService(store: opened),
                    handshake: handshake, version: TestRelay.version, onRequest: {},
                    diagnostics: { _ in }, sessionDiagnostics: { _ in },
                    accessKeys: accessKeys, auditKeys: auditKeys
                )
            }
        )
    }

    var arguments: [String] { ["--socket-path", folder.socket.path] }

    func stop() async {
        await server.stop()
    }

    /// Removes the relay's folder at once, socket and lock file included,
    /// and stops the relay in the background; for `defer`, which cannot
    /// await. The folder is removed synchronously so a test run that ends
    /// before the stop finishes leaves no files behind; the stopping relay
    /// only closes its descriptors.
    func remove() {
        folder.remove()
        let server = server
        Task { await server.stop() }
    }
}

/// A listener at `path` that reads one handshake line from the first client
/// and answers it with `reply`, or never answers when `reply` is nil. It
/// stands in for an app of another version, or one that hangs.
final class FakeRelay: @unchecked Sendable {
    private let listener: Int32
    private let lock = NSLock()
    private var client: Int32 = -1
    private var line: Data?

    init(path: String, reply: String?) throws {
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { throw POSIXError(.init(rawValue: errno)!) }
        // The accepted socket inherits SO_NOSIGPIPE from the listener, even
        // when the helper is already gone (observed on macOS 27.3), so the
        // reply to a helper that gave up fails with EPIPE instead of raising
        // SIGPIPE in the test process.
        var on: Int32 = 1
        guard setsockopt(listener, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            let code = errno
            Darwin.close(listener)
            throw POSIXError(.init(rawValue: code)!)
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(listener, 1) == 0 else {
            let code = errno
            Darwin.close(listener)
            throw POSIXError(.init(rawValue: code)!)
        }
        let listening = listener
        Thread.detachNewThread { [self] in
            let client = accept(listening, nil, nil)
            guard client >= 0 else { return }
            var line = Data()
            var byte: UInt8 = 0
            while Darwin.read(client, &byte, 1) == 1, byte != UInt8(ascii: "\n") {
                line.append(byte)
            }
            lock.withLock {
                self.client = client
                self.line = line
            }
            if let reply {
                let data = Array((reply + "\n").utf8)
                _ = data.withUnsafeBytes { Darwin.write(client, $0.baseAddress, $0.count) }
            }
        }
    }

    /// The handshake line the client sent, parsed, once it arrived.
    var handshake: [String: Any]? {
        lock.withLock { line }.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    /// Returns once a handshake line has arrived.
    func handshakeReceived() async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: HelperProcess.timeout)
        while lock.withLock({ line }) == nil {
            guard clock.now < deadline else { throw HelperProcess.HarnessError.timeout("the handshake") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func close() {
        Darwin.close(listener)
        lock.withLock {
            if client >= 0 { Darwin.close(client) }
            client = -1
        }
    }
}

/// A store file created by this build's `BerryStore` in its own temporary
/// directory, with no MCP projects unless `addProjects` saves some.
struct TemporaryStore: Sendable {
    let directory: URL
    let path: String

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("berrydb-mcp-stdio-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        path = directory.appendingPathComponent("store.sqlite").path
        _ = try BerryStore(path: path)
    }

    /// Creates the folder `name` beside the store and returns its path with
    /// symbolic links resolved, the form the helper reports a working
    /// directory in.
    func folder(_ name: String) throws -> String {
        let folder = directory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let resolved = realpath(folder.path, nil) else { throw CocoaError(.fileNoSuchFile) }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Saves one enabled project per name, each with `folder` as its only
    /// workspace folder, sealed under a throwaway key that is stored
    /// nowhere. Projects sharing a folder tie for every workspace inside it.
    func addProjects(named names: [String], sharingFolder folder: String) throws {
        let store = try BerryStore(path: path)
        let key = SymmetricKey(size: .bits256)
        for name in names {
            let project = MCPProject(name: name, isEnabled: true, workspaceRoots: [folder])
            try store.saveMCPProject(project, sealingKey: key, previousKey: key)
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}
