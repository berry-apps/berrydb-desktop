@testable import BerryCore
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing
@testable import BerryUI

/// Stands in for the launcher that runs a process: records each command it
/// is asked to run and answers from `reply`, so no tool starts.
final class RecordingToolLauncher: ExternalToolLauncher, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [ExternalToolCommand] = []
    private let reply: @Sendable (ExternalToolCommand) -> ExternalToolOutput

    init(reply: @escaping @Sendable (ExternalToolCommand) -> ExternalToolOutput = { _ in ExternalToolOutput(terminationStatus: 0) }) {
        self.reply = reply
    }

    var commands: [ExternalToolCommand] { lock.withLock { recorded } }

    func run(_ command: ExternalToolCommand) async throws -> ExternalToolOutput {
        lock.withLock { recorded.append(command) }
        return reply(command)
    }
}

/// Records every prompt and gives each the same answer.
final class RecordingToolPrompter: WritePrompter, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [WritePrompt] = []
    private let answer: WritePromptAnswer

    init(_ answer: WritePromptAnswer) {
        self.answer = answer
    }

    var prompts: [WritePrompt] { lock.withLock { recorded } }

    func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
        lock.withLock { recorded.append(prompt) }
        return answer
    }
}

enum ExternalToolFixture {
    /// Output of the real tools, kept as they printed it:
    /// `mysqldump-8.4.13.sql` is `mysqldump --routines` of a three-table
    /// database, `pg_dump-16.16-clean.sql` is `pg_dump --clean --if-exists`
    /// of the same tables with two functions, a view and two indexes, and
    /// `pg_restore-16.16-list.txt` is `pg_restore --list` of the `-Fc`
    /// archive of that database. The rows hold quotes, backslashes and text
    /// that reads like statements.
    static func url(_ name: String) throws -> URL {
        try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures/ExternalTools"))
    }

    static func text(_ name: String) throws -> String {
        try String(contentsOf: url(name), encoding: .utf8)
    }

    /// A session named "Shop" on the database "shop" whose connection only
    /// records. The profile has a password, so a test can tell whether a
    /// command was given it.
    static func session(driver: DriverID, isProduction: Bool, transactions: Bool = true) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: isProduction,
            config: ConnectionConfig(
                driver: driver, name: "Shop", host: "db.example", port: 5432,
                username: "app", password: password, database: "shop", tlsMode: .disable
            ),
            connection: RecordedConnection(matching: .contains), capabilities: Capabilities(transactions: transactions),
            dialect: TestSQLDialect(), driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
    }

    static let password = "fixture-password"

    /// The English strings alone, so a test reads the same text whatever
    /// language the machine runs in.
    static func english() throws -> Bundle {
        let path = try #require(berryModuleBundle.path(forResource: "en", ofType: "lproj"))
        return try #require(Bundle(path: path))
    }

    static func temporaryScript(_ contents: String) throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory() + "berrydb-tool-\(UUID().uuidString).sql")
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    static let psql = URL(fileURLWithPath: "/nonexistent/bin/psql")
    static let mysql = URL(fileURLWithPath: "/nonexistent/bin/mysql")
    static let pgRestore = URL(fileURLWithPath: "/nonexistent/bin/pg_restore")
}
