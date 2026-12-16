import Foundation
import Testing
@testable import BerryCore

@Suite("SQLCLIImporter Tests")
struct SQLCLIImporterTests {
    @Test("Builds correct psql arguments without leaking password in arg list")
    func testPsqlArguments() {
        let file = URL(fileURLWithPath: "/tmp/dump.sql")
        let args = SQLCLIImporter.buildArguments(
            for: .psql,
            fileURL: file,
            host: "127.0.0.1",
            port: 5432,
            database: "testdb",
            user: "postgres"
        )
        
        #expect(args.contains("-h"))
        #expect(args.contains("127.0.0.1"))
        #expect(args.contains("-p"))
        #expect(args.contains("5432"))
        #expect(args.contains("-U"))
        #expect(args.contains("postgres"))
        #expect(args.contains("-w"))
        #expect(args.contains("-d"))
        #expect(args.contains("dbname='testdb'"))
        #expect(args.contains("-f"))
        #expect(args.contains("/tmp/dump.sql"))
    }

    @Test("Builds correct sqlite3 arguments")
    func testSqliteArguments() {
        let file = URL(fileURLWithPath: "/tmp/dump.sql")
        let args = SQLCLIImporter.buildArguments(
            for: .sqlite3,
            fileURL: file,
            host: nil,
            port: nil,
            database: "/tmp/target.db",
            user: nil
        )
        
        #expect(args == ["-bail", "/tmp/target.db"])
    }

    @Test("Builds correct pg_restore arguments")
    func testPgRestoreArguments() {
        let file = URL(fileURLWithPath: "/tmp/dump.pgdump")
        let args = SQLCLIImporter.buildArguments(
            for: .pg_restore,
            fileURL: file,
            host: "localhost",
            port: 5432,
            database: "testdb",
            user: "pguser"
        )

        #expect(args.contains("-w"))
        #expect(args.contains("-h"))
        #expect(args.contains("localhost"))
        #expect(args.contains("-p"))
        #expect(args.contains("5432"))
        #expect(args.contains("-U"))
        #expect(args.contains("pguser"))
        #expect(args.contains("-d"))
        #expect(args.contains("dbname='testdb'"))
        #expect(args.contains("/tmp/dump.pgdump"))
        #expect(!args.contains("-f"))
    }

    @Test("Builds correct mysql arguments")
    func testMysqlArguments() {
        let file = URL(fileURLWithPath: "/tmp/dump.sql")
        let args = SQLCLIImporter.buildArguments(
            for: .mysql,
            fileURL: file,
            host: "127.0.0.1",
            port: 3306,
            database: "mysqldb",
            user: "root"
        )

        #expect(args.contains("-h"))
        #expect(args.contains("127.0.0.1"))
        #expect(args.contains("-P"))
        #expect(args.contains("3306"))
        #expect(args.contains("-u"))
        #expect(args.contains("root"))
        #expect(args.last == "--database=mysqldb")
    }

    @Test("Finds local sqlite3 executable on system")
    func testFindExecutable() {
        let sqliteURL = SQLCLIImporter.findExecutable(.sqlite3)
        #expect(sqliteURL != nil)
        if let url = sqliteURL {
            #expect(FileManager.default.isExecutableFile(atPath: url.path))
        }
    }

    @Test("Finds pg_restore in a keg-only Homebrew libpq when nothing is linked")
    func testFindsKegOnlyLibpq() {
        let url = SQLCLIImporter.findExecutable(
            .pg_restore,
            environmentPATH: "/usr/bin:/bin",
            listDirectory: { _ in [] },
            isExecutable: { $0 == "/opt/homebrew/opt/libpq/bin/pg_restore" }
        )
        #expect(url?.path == "/opt/homebrew/opt/libpq/bin/pg_restore")
    }

    @Test("Finds pg_restore in Postgres.app")
    func testFindsPostgresApp() {
        let path = "/Applications/Postgres.app/Contents/Versions/latest/bin/pg_restore"
        let url = SQLCLIImporter.findExecutable(
            .pg_restore,
            environmentPATH: nil,
            listDirectory: { _ in [] },
            isExecutable: { $0 == path }
        )
        #expect(url?.path == path)
    }

    @Test("Prefers the highest versioned postgresql keg, compared numerically")
    func testVersionedKegsSortNumerically() {
        let dirs = SQLCLIImporter.searchDirectories(
            for: .pg_restore,
            environmentPATH: nil,
            listDirectory: { dir in
                switch dir {
                case "/opt/homebrew/opt": ["postgresql@9.6", "postgresql@17", "postgresql@16", "libpq", "openssl@3"]
                case "/opt/local/lib": ["postgresql13", "postgresql9", "mysql8"]
                default: []
                }
            }
        )
        let kegs = dirs.filter { $0.hasPrefix("/opt/homebrew/opt/postgresql@") }
        #expect(kegs == [
            "/opt/homebrew/opt/postgresql@17/bin",
            "/opt/homebrew/opt/postgresql@16/bin",
            "/opt/homebrew/opt/postgresql@9.6/bin",
        ])
        let ports = dirs.filter { $0.hasPrefix("/opt/local/lib/") }
        #expect(ports == ["/opt/local/lib/postgresql13/bin", "/opt/local/lib/postgresql9/bin"])
        #expect(!dirs.contains("/opt/homebrew/opt/openssl@3/bin"))
    }

    @Test("Linked locations are searched before kegs and app bundles")
    func testLinkedDirectoriesComeFirst() {
        let dirs = SQLCLIImporter.searchDirectories(
            for: .pg_restore,
            environmentPATH: nil,
            listDirectory: { _ in [] }
        )
        #expect(Array(dirs.prefix(4)) == ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"])
        let libpq = dirs.firstIndex(of: "/opt/homebrew/opt/libpq/bin")
        let app = dirs.firstIndex(of: "/Applications/Postgres.app/Contents/Versions/latest/bin")
        #expect(libpq != nil && app != nil)
    }

    @Test("Falls back to the process PATH, without duplicates")
    func testFallsBackToProcessPATH() {
        let dirs = SQLCLIImporter.searchDirectories(
            for: .pg_restore,
            environmentPATH: "/custom/pg/bin:/usr/bin::/custom/pg/bin",
            listDirectory: { _ in [] }
        )
        #expect(dirs.last == "/custom/pg/bin")
        #expect(dirs.filter { $0 == "/usr/bin" }.count == 1)
        #expect(dirs.filter { $0 == "/custom/pg/bin" }.count == 1)
        #expect(!dirs.contains(""))
    }

    @Test("Finds mysql in a keg-only Homebrew mysql-client")
    func testFindsKegOnlyMySQLClient() {
        let url = SQLCLIImporter.findExecutable(
            .mysql,
            environmentPATH: nil,
            listDirectory: { _ in [] },
            isExecutable: { $0 == "/opt/homebrew/opt/mysql-client/bin/mysql" }
        )
        #expect(url?.path == "/opt/homebrew/opt/mysql-client/bin/mysql")
    }

    @Test("PostgreSQL locations are not searched for sqlite3")
    func testSqliteSearchStaysNarrow() {
        let dirs = SQLCLIImporter.searchDirectories(
            for: .sqlite3,
            environmentPATH: nil,
            listDirectory: { _ in ["postgresql@17"] }
        )
        #expect(!dirs.contains { $0.contains("postgres") || $0.contains("libpq") })
    }

    @Test("Relative PATH entries are ignored")
    func testRelativePATHEntriesIgnored() {
        let dirs = SQLCLIImporter.searchDirectories(
            for: .pg_restore,
            environmentPATH: ".:bin:./tools:/abs/bin",
            listDirectory: { _ in [] }
        )
        #expect(dirs.allSatisfy { $0.hasPrefix("/") })
        #expect(dirs.last == "/abs/bin")
    }

    @Test("A bundled pg_restore wins over a Homebrew one")
    func bundledPgRestoreWinsOverHomebrew() {
        let bundled = "/Apps/BerryDB.app/Contents/Helpers"
        let url = SQLCLIImporter.findExecutable(
            .pg_restore,
            environmentPATH: nil,
            bundledHelpers: bundled,
            sandboxed: false,
            listDirectory: { _ in [] },
            isExecutable: { $0 == "\(bundled)/pg_restore" || $0 == "/opt/homebrew/opt/libpq/bin/pg_restore" }
        )
        #expect(url?.path == "\(bundled)/pg_restore")
    }

    @Test("A sandboxed search probes only the bundled helpers and /usr/bin")
    func sandboxedSearchSkipsHomebrew() {
        let bundled = "/Apps/BerryDB.app/Contents/Helpers"
        let dirs = SQLCLIImporter.searchDirectories(
            for: .psql,
            environmentPATH: "/opt/homebrew/bin:/abs/bin",
            bundledHelpers: bundled,
            sandboxed: true,
            listDirectory: { _ in ["postgresql@17"] }
        )
        #expect(dirs == [bundled, "/usr/bin"])

        let url = SQLCLIImporter.findExecutable(
            .psql,
            environmentPATH: "/opt/homebrew/bin",
            bundledHelpers: bundled,
            sandboxed: true,
            listDirectory: { _ in [] },
            isExecutable: { $0 == "/opt/homebrew/bin/psql" }
        )
        #expect(url == nil)
    }

    @Test("The bundled helpers are not searched for mysql")
    func mysqlIsNotLookedForInHelpers() {
        let bundled = "/Apps/BerryDB.app/Contents/Helpers"
        let dirs = SQLCLIImporter.searchDirectories(
            for: .mysql,
            environmentPATH: nil,
            bundledHelpers: bundled,
            sandboxed: false,
            listDirectory: { _ in [] }
        )
        #expect(!dirs.contains(bundled))

        let sandboxedDirs = SQLCLIImporter.searchDirectories(
            for: .mysql,
            environmentPATH: nil,
            bundledHelpers: bundled,
            sandboxed: true,
            listDirectory: { _ in [] }
        )
        #expect(sandboxedDirs == ["/usr/bin"])
    }
}
