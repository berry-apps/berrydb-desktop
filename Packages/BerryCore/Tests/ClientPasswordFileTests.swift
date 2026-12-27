import BerryDriverKit
import Foundation
import Testing
@testable import BerryCore

@Suite("Client password file")
struct ClientPasswordFileTests {
    private let fileManager = FileManager.default
    /// Holds what a test writes. Made by the tests that need it, which
    /// remove it again.
    private let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("ClientPasswordFileTests-\(UUID().uuidString)", isDirectory: true)

    private func text(_ file: ClientPasswordFile) -> String {
        String(decoding: file.contents, as: UTF8.self)
    }

    private func permissions(_ url: URL) throws -> Int? {
        try fileManager.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }

    // MARK: - Option file

    /// Each password with the value `my_print_defaults` 8.4.13 was given
    /// for it and printed back as the password.
    @Test(
        "An option file quotes the password and escapes what would end the value or the line",
        arguments: [
            ("plain", #""plain""#),
            ("a:b", #""a:b""#),
            (#"a\b"#, #""a\\b""#),
            (#"end\"#, #""end\\""#),
            (#"q"d"#, #""q\"d""#),
            ("s'q", #""s'q""#),
            ("h#ash", #""h#ash""#),
            ("#lead; and = [client]", "\"#lead; and = [client]\""),
            (" lead and trail ", #"" lead and trail ""#),
            ("new\nline", #""new\nline""#),
            ("cr\rlf\r\n", #""cr\rlf\r\n""#),
            ("tab\there", "\"tab\there\""),
            (#"\n is two characters"#, #""\\n is two characters""#),
            ("mật khẩu ✓ à", "\"mật khẩu ✓ à\""),
        ]
    )
    func optionFileQuoting(password: String, value: String) throws {
        let file = try ClientPasswordFile.mysqlOptionFile(password: password, for: .mysql)
        #expect(text(file) == "[client]\npassword=\(value)\n")
    }

    @Test("An option file refuses a password it cannot hold on one line")
    func optionFileRefusals() throws {
        #expect(throws: ClientPasswordFileError.unsupportedCharacter(.mysql)) {
            try ClientPasswordFile.mysqlOptionFile(password: "nul\u{0}here", for: .mysql)
        }
        // `password=""` takes 11 bytes of the line.
        let longest = String(repeating: "a", count: ClientPasswordFile.mysqlLineLimit - 11)
        let file = try ClientPasswordFile.mysqlOptionFile(password: longest, for: .mysql)
        #expect(text(file).split(separator: "\n").last?.utf8.count == ClientPasswordFile.mysqlLineLimit)
        #expect(throws: ClientPasswordFileError.passwordTooLong(.mysql)) {
            try ClientPasswordFile.mysqlOptionFile(password: longest + "a", for: .mysql)
        }
        // An escape counts as the two bytes it is written as.
        #expect(throws: ClientPasswordFileError.passwordTooLong(.mysql)) {
            try ClientPasswordFile.mysqlOptionFile(password: String(longest.dropLast()) + "\\", for: .mysql)
        }
    }

    // MARK: - PostgreSQL password file

    @Test("A PostgreSQL password file keeps a hash sign, quotes, spaces and non-ASCII text as they are")
    func pgpassPlainCharacters() throws {
        let password = "#h'a\"s h à ✓ "
        let file = try ClientPasswordFile.pgpass(host: "db.example", port: 5432, user: "app", password: password, for: .psql)
        #expect(text(file) == "db.example:5432:*:app:\(password)\n")
        // A carriage return inside the line is kept; only one at the end
        // is taken for part of the line ending.
        let inner = try ClientPasswordFile.pgpass(host: "db.example", port: 5432, user: "app", password: "a\rb", for: .psql)
        #expect(text(inner) == "db.example:5432:*:app:a\rb\n")
    }

    @Test(
        "A PostgreSQL password file refuses what one line cannot hold",
        arguments: ["line\nfeed", "crlf\r\ninside", "ends with crlf\r\n", "ends with cr\r", "nul\u{0}here"]
    )
    func pgpassRefusals(password: String) {
        for executable in [CLIExecutable.psql, .pg_restore] {
            #expect(throws: ClientPasswordFileError.unsupportedCharacter(executable)) {
                try ClientPasswordFile.pgpass(host: "db.example", port: 5432, user: "app", password: password, for: executable)
            }
        }
    }

    @Test("A host or user name with a line break is refused too, since it would start a second line")
    func pgpassRefusesLineBreakInKey() {
        #expect(throws: ClientPasswordFileError.unsupportedCharacter(.psql)) {
            try ClientPasswordFile.pgpass(host: "db\nother:*:*:*:x", port: 5432, user: "app", password: "pw", for: .psql)
        }
        #expect(throws: ClientPasswordFileError.unsupportedCharacter(.psql)) {
            try ClientPasswordFile.pgpass(host: "db.example", port: 5432, user: "app\r\nx", password: "pw", for: .psql)
        }
    }

    @Test("Each refusal says which tool was not started")
    func refusalsNameTheTool() {
        for executable in [CLIExecutable.psql, .pg_restore, .mysql] {
            for error in [ClientPasswordFileError.unsupportedCharacter(executable), .passwordTooLong(executable)] {
                #expect(error.localizedDescription.hasPrefix("\(executable.binaryName) was not started: "))
            }
        }
        #expect(ClientPasswordFileError.directoryNotPrivate.localizedDescription.hasPrefix("The command-line client was not started: "))
    }

    // MARK: - Directory

    @Test("The directory is created for its owner only, and one this user owns is closed to others")
    func directoryIsPrivate() throws {
        try fileManager.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? fileManager.removeItem(at: scratch) }
        let directory = scratch.appendingPathComponent("auth", isDirectory: true)
        let file = try ClientPasswordFile.mysqlOptionFile(password: "pw", for: .mysql)

        let first = try file.write(in: directory)
        #expect(try permissions(directory) == 0o700)
        #expect(try permissions(first) == 0o600)
        ToolRunFile.remove(first)

        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        let second = try file.write(in: directory)
        defer { ToolRunFile.remove(second) }
        #expect(try permissions(directory) == 0o700)
        #expect(try Data(contentsOf: second) == file.contents)
    }

    @Test("A link or a file where the directory should be is refused, and nothing is written through it")
    func directoryThatIsNotOneIsRefused() throws {
        try fileManager.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? fileManager.removeItem(at: scratch) }
        let file = try ClientPasswordFile.pgpass(host: "db.example", port: 5432, user: "app", password: "pw", for: .psql)

        let elsewhere = scratch.appendingPathComponent("elsewhere", isDirectory: true)
        try fileManager.createDirectory(at: elsewhere, withIntermediateDirectories: false)
        let link = scratch.appendingPathComponent("link")
        try fileManager.createSymbolicLink(at: link, withDestinationURL: elsewhere)
        #expect(throws: ClientPasswordFileError.directoryNotPrivate) { try file.write(in: link) }
        #expect(try fileManager.contentsOfDirectory(atPath: elsewhere.path).isEmpty)

        let plain = scratch.appendingPathComponent("plain")
        #expect(fileManager.createFile(atPath: plain.path, contents: Data()))
        #expect(throws: ClientPasswordFileError.directoryNotPrivate) { try file.write(in: plain) }
    }

    // MARK: - Files left by earlier runs

    @Test("Files an earlier run left are removed whatever their age; a file in use and other files stay")
    func leftoverFilesAreRemoved() throws {
        try fileManager.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? fileManager.removeItem(at: scratch) }
        let directory = scratch.appendingPathComponent("auth", isDirectory: true)
        let pgpass = try ClientPasswordFile.pgpass(host: "db.example", port: 5432, user: "app", password: "pw", for: .psql)
        let held = try pgpass.write(in: directory)
        defer { ToolRunFile.remove(held) }

        // Written a moment ago, as by a run that was then killed.
        let leftovers = [
            directory.appendingPathComponent("pgpass-\(UUID().uuidString)"),
            directory.appendingPathComponent("client-\(UUID().uuidString).cnf"),
        ]
        let others = [
            directory.appendingPathComponent("pgpass-not-a-uuid"),
            directory.appendingPathComponent("client-\(UUID().uuidString).cnf.bak"),
            directory.appendingPathComponent("notes.txt"),
        ]
        for url in leftovers + others {
            #expect(fileManager.createFile(atPath: url.path, contents: Data("left behind\n".utf8)))
        }

        ClientPasswordFile.removeFilesLeftByEarlierRuns(in: directory)

        for url in leftovers {
            #expect(!fileManager.fileExists(atPath: url.path), "\(url.lastPathComponent)")
        }
        for url in others + [held] {
            #expect(fileManager.fileExists(atPath: url.path), "\(url.lastPathComponent)")
        }
        #expect(try Data(contentsOf: held) == pgpass.contents)
    }

    /// A sweep by a second import, or by another copy of the app at launch,
    /// can open a new file before its writer has locked it. Counted rather
    /// than checked one by one, so a failure reports how often it happened.
    @Test("A sweep that runs while files are written removes none of them")
    func concurrentSweepKeepsNewFiles() async throws {
        try fileManager.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? fileManager.removeItem(at: scratch) }
        let directory = scratch.appendingPathComponent("auth", isDirectory: true)
        let file = try ClientPasswordFile.mysqlOptionFile(password: "pw", for: .mysql)
        ToolRunFile.remove(try file.write(in: directory))

        let sweeper = Task.detached {
            while !Task.isCancelled { ToolRunFile.removeStale(kind: file.kind, in: directory) }
        }
        var missing = 0
        for _ in 0..<6000 {
            let url = try ToolRunFile.write(file.contents, kind: file.kind, in: directory)
            if !fileManager.fileExists(atPath: url.path) { missing += 1 }
            ToolRunFile.remove(url)
        }
        sweeper.cancel()
        await sweeper.value
        #expect(missing == 0)
    }

    @Test("Quitting removes the files of runs still going, in the given directory only")
    func quitRemovesFilesInUse() throws {
        try fileManager.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? fileManager.removeItem(at: scratch) }
        let directory = scratch.appendingPathComponent("auth", isDirectory: true)
        let other = scratch.appendingPathComponent("other", isDirectory: true)
        let pgpass = try ClientPasswordFile.pgpass(host: "db.example", port: 5432, user: "app", password: "pw", for: .psql)
        let option = try ClientPasswordFile.mysqlOptionFile(password: "pw", for: .mysql)
        let running = [try pgpass.write(in: directory), try option.write(in: directory)]
        let elsewhere = try pgpass.write(in: other)
        defer { ToolRunFile.remove(elsewhere) }

        ClientPasswordFile.removeFilesInUse(in: directory)

        #expect(try fileManager.contentsOfDirectory(atPath: directory.path).isEmpty)
        #expect(fileManager.fileExists(atPath: elsewhere.path))
        // The run's own cleanup may still follow.
        running.forEach(ToolRunFile.remove)
    }

    @Test("Looking for leftovers creates nothing and follows no link")
    func leftoverSweepOfAMissingOrForeignDirectory() throws {
        try fileManager.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? fileManager.removeItem(at: scratch) }
        let missing = scratch.appendingPathComponent("auth", isDirectory: true)
        ClientPasswordFile.removeFilesLeftByEarlierRuns(in: missing)
        #expect(!fileManager.fileExists(atPath: missing.path))

        let elsewhere = scratch.appendingPathComponent("elsewhere", isDirectory: true)
        try fileManager.createDirectory(at: elsewhere, withIntermediateDirectories: false)
        let kept = elsewhere.appendingPathComponent("pgpass-\(UUID().uuidString)")
        #expect(fileManager.createFile(atPath: kept.path, contents: Data("kept\n".utf8)))
        let link = scratch.appendingPathComponent("link")
        try fileManager.createSymbolicLink(at: link, withDestinationURL: elsewhere)
        ClientPasswordFile.removeFilesLeftByEarlierRuns(in: link)
        #expect(fileManager.fileExists(atPath: kept.path))
    }
}
