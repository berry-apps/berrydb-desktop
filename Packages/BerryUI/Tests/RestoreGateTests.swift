@testable import BerryCore
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing
@testable import BerryUI

/// Restore through pg_restore, which reads the archive and sends its
/// statements itself: the run is approved as a whole before the restore
/// process exists.
@Suite("Restore through pg_restore")
struct RestoreGateTests {
    /// A file that stands in for an archive. Nothing reads it: the
    /// launcher answers for pg_restore.
    private func archive() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory() + "berrydb-archive-\(UUID().uuidString).dump")
        try Data("PGDMP".utf8).write(to: url)
        return url
    }

    /// Answers `--list` with `listing`, or fails it when nil, and lets the
    /// restore itself succeed.
    private func launcher(listing: String?, witness: PasswordFileWitness? = nil) -> RecordingToolLauncher {
        RecordingToolLauncher { command in
            witness?.look(command)
            guard command.arguments.first == "--list" else { return ExternalToolOutput(terminationStatus: 0) }
            guard let listing else {
                return ExternalToolOutput(terminationStatus: 1, standardError: Data("pg_restore: error: unsupported version".utf8))
            }
            return ExternalToolOutput(terminationStatus: 0, standardOutput: Data(listing.utf8))
        }
    }

    private func restore(
        _ file: URL, into session: Session, clean: Bool, presenter: (any WritePrompter)?, launcher: RecordingToolLauncher
    ) async throws -> (PGRestoreOutcome, String) {
        try await RestoreDumpSheet.runPGRestore(
            fileURL: file, exeURL: ExternalToolFixture.pgRestore, session: session,
            clean: clean, skipOwnershipAndPrivileges: true, presenter: presenter, launcher: launcher
        )
    }

    @Test func pgRestoreCleanIsDestructive() async throws {
        let file = try archive()
        defer { try? FileManager.default.removeItem(at: file) }
        let cleaning = ExternalToolPlan(
            executable: .pg_restore, executableURL: ExternalToolFixture.pgRestore, fileURL: file,
            clean: true, skipOwnershipAndPrivileges: true
        )
        let keeping = ExternalToolPlan(
            executable: .pg_restore, executableURL: ExternalToolFixture.pgRestore, fileURL: file,
            clean: false, skipOwnershipAndPrivileges: true
        )
        #expect(ExternalToolRun(plan: cleaning, estimate: nil).destructive)
        #expect(ExternalToolRun(plan: cleaning, estimate: nil).flags == ["--clean", "--if-exists", "--no-owner", "--no-privileges"])
        #expect(!ExternalToolRun(plan: keeping, estimate: nil).destructive)
        #expect(ExternalToolRun(plan: keeping, estimate: nil).flags == ["--no-owner", "--no-privileges"])

        let session = ExternalToolFixture.session(driver: .postgres, isProduction: true)
        let typed = RecordingToolPrompter(.approved(typed: "shop"))
        let witness = PasswordFileWitness()
        let started = launcher(listing: try ExternalToolFixture.text("pg_restore-16.16-list.txt"), witness: witness)
        let (outcome, _) = try await restore(file, into: session, clean: true, presenter: typed, launcher: started)

        #expect(outcome == .succeeded)
        let prompt = try #require(typed.prompts.first)
        #expect(typed.prompts.count == 1)
        #expect(prompt.level == .typedConfirm(
            objectName: "shop", reason: .externalToolOnProduction(tool: "pg_restore", destructive: true)
        ))
        #expect(try WriteEstimateText.lines(for: prompt, bundle: ExternalToolFixture.english()) == [
            "Run by pg_restore with --clean --if-exists --no-owner --no-privileges",
            "Archive: 3 table(s), 3 with data, 2 index(es)",
            "--clean will DROP 3 table(s) and the other archived objects before restoring them.",
        ])
        #expect(started.commands.count == 2)
        let run = try #require(started.commands.last)
        #expect(run.arguments.contains("--clean") && run.arguments.last == file.path(percentEncoded: false))
        // The listing before the approval names no password file; the
        // restore reads the password from one that is gone afterwards.
        #expect(started.commands.first?.passwordFilePath == nil)
        #expect(!(Array(run.environment.values) + run.arguments).contains { $0.contains(ExternalToolFixture.password) })
        let passwordFile = try #require(run.passwordFilePath)
        #expect(witness.sightings == [PasswordFileWitness.Sighting(
            text: "db.example:5432:*:app:\(ExternalToolFixture.password)\n", permissions: 0o600, directoryPermissions: 0o700
        )])
        #expect(!FileManager.default.fileExists(atPath: passwordFile))

        let kept = RecordingToolPrompter(.declined)
        await #expect(throws: DriverError.self) {
            _ = try await restore(
                file, into: session, clean: false, presenter: kept,
                launcher: launcher(listing: try ExternalToolFixture.text("pg_restore-16.16-list.txt"))
            )
        }
        #expect(kept.prompts.map(\.level) == [
            .typedConfirm(objectName: "shop", reason: .externalToolOnProduction(tool: "pg_restore", destructive: false)),
        ])
        let keptPrompt = try #require(kept.prompts.first)
        #expect(try WriteEstimateText.lines(for: keptPrompt, bundle: ExternalToolFixture.english()) == [
            "Run by pg_restore with --no-owner --no-privileges",
            "Archive: 3 table(s), 3 with data, 2 index(es)",
        ])
    }

    /// The listing is what pg_restore 16.16 printed for an archive of three
    /// tables with rows, two indexes, a view, a sequence and two functions.
    @Test func pgRestoreListCountsTables() throws {
        let listing = try ExternalToolFixture.text("pg_restore-16.16-list.txt")
        #expect(listing.contains("; Selected TOC Entries:"))
        #expect(PGRestoreListing.contents(ofListing: listing) == ArchiveEstimate(tables: 3, tablesWithData: 3, indexes: 2))

        // A partition is attached by an entry of its own, which creates no
        // table or index, and other entry types share a word with these.
        let partitioned = """
            ;
            ; Selected TOC Entries:
            ;
            215; 1259 16385 TABLE public measurements postgres
            216; 1259 16388 TABLE public measurements_2026 postgres
            3460; 0 0 TABLE ATTACH public measurements_2026 postgres
            217; 1259 16391 FOREIGN TABLE public remote_rows postgres
            3320; 1259 16394 INDEX public measurements_idx postgres
            3321; 1259 16395 INDEX public measurements_2026_idx postgres
            3461; 0 0 INDEX ATTACH public measurements_2026_idx postgres
            3470; 0 16388 TABLE DATA public measurements_2026 postgres
            3471; 0 16400 MATERIALIZED VIEW DATA public totals postgres
            """
        #expect(PGRestoreListing.contents(ofListing: partitioned) == ArchiveEstimate(tables: 2, tablesWithData: 1, indexes: 2))

        #expect(PGRestoreListing.contents(ofListing: "; Selected TOC Entries:\n;\n") == ArchiveEstimate())
        #expect(PGRestoreListing.contents(ofListing: "pg_restore: error: input file does not appear to be a valid archive") == nil)
        #expect(PGRestoreListing.contents(ofListing: "") == nil)
    }

    /// Listing an archive is the one run before the approval. It is given
    /// the path and nothing that reaches the server.
    @Test func listingBeforeTheApprovalIsGivenNoConnection() async throws {
        let file = try archive()
        defer { try? FileManager.default.removeItem(at: file) }
        let command = PGRestoreListing.command(
            executableURL: ExternalToolFixture.pgRestore, fileURL: file,
            inheritedEnvironment: ["PGPASSWORD": "inherited", "PGHOST": "elsewhere", "PGSERVICE": "svc", "HOME": "/home/user"]
        )
        #expect(command.arguments == ["--list", file.path(percentEncoded: false)])
        #expect(command.environment == ["HOME": "/home/user", "LC_ALL": "C"])
        #expect(command.standardInput == nil)

        let session = ExternalToolFixture.session(driver: .postgres, isProduction: true)
        let refused = launcher(listing: try ExternalToolFixture.text("pg_restore-16.16-list.txt"))
        await #expect(throws: DriverError.self) {
            _ = try await restore(file, into: session, clean: true, presenter: RecordingToolPrompter(.declined), launcher: refused)
        }

        #expect(refused.commands.count == 1)
        let listing = try #require(refused.commands.first)
        #expect(listing.executableURL == ExternalToolFixture.pgRestore)
        #expect(listing.arguments == ["--list", file.path(percentEncoded: false)])
        #expect(!listing.environment.keys.contains { $0.hasPrefix("PG") })
        #expect(!listing.environment.values.contains(ExternalToolFixture.password))
    }

    /// An archive that cannot be listed gives no estimate. The restore is
    /// still approved by typing the name, and `--clean` alone makes it
    /// destructive.
    @Test func failedListingStillAsksOnProduction() async throws {
        let file = try archive()
        defer { try? FileManager.default.removeItem(at: file) }
        let session = ExternalToolFixture.session(driver: .postgres, isProduction: true)

        for clean in [true, false] {
            let declined = RecordingToolPrompter(.declined)
            let unlisted = launcher(listing: nil)
            await #expect(throws: DriverError.self) {
                _ = try await restore(file, into: session, clean: clean, presenter: declined, launcher: unlisted)
            }
            let prompt = try #require(declined.prompts.first)
            #expect(prompt.level == .typedConfirm(
                objectName: "shop", reason: .externalToolOnProduction(tool: "pg_restore", destructive: clean)
            ))
            #expect(prompt.estimate == nil)
            #expect(try WriteEstimateText.lines(for: prompt, bundle: ExternalToolFixture.english()).last
                == "No estimate: the archive could not be listed.")
            #expect(unlisted.commands.count == 1)
        }

        let unasked = launcher(listing: nil)
        await #expect(throws: DriverError.self) {
            _ = try await restore(file, into: session, clean: false, presenter: nil, launcher: unasked)
        }
        #expect(unasked.commands.count == 1)
    }

    /// Off production the restore asks nothing here: the sheet's own
    /// switch is what confirms it.
    @Test func offProductionRestoreAsksNothing() async throws {
        let file = try archive()
        defer { try? FileManager.default.removeItem(at: file) }
        let session = ExternalToolFixture.session(driver: .postgres, isProduction: false)
        let silent = RecordingToolPrompter(.declined)
        let started = launcher(listing: try ExternalToolFixture.text("pg_restore-16.16-list.txt"))

        _ = try await restore(file, into: session, clean: true, presenter: silent, launcher: started)

        #expect(silent.prompts.isEmpty)
        #expect(started.commands.count == 2)
    }

    /// What pg_restore printed still decides how the restore ended.
    @Test func restoreOutcomeComesFromWhatPGRestorePrinted() async throws {
        let file = try archive()
        defer { try? FileManager.default.removeItem(at: file) }
        let session = ExternalToolFixture.session(driver: .postgres, isProduction: false)
        let warned = RecordingToolLauncher { command in
            command.arguments.first == "--list"
                ? ExternalToolOutput(terminationStatus: 1)
                : ExternalToolOutput(
                    terminationStatus: 1,
                    standardError: Data("pg_restore: error: could not execute query\npg_restore: warning: errors ignored on restore: 2\n".utf8)
                )
        }

        let (outcome, log) = try await restore(file, into: session, clean: false, presenter: nil, launcher: warned)

        #expect(outcome == .completedWithIgnoredErrors(count: 2))
        #expect(log.hasSuffix("errors ignored on restore: 2"))
    }
}
