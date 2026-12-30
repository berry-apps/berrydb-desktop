import BerryDriverKit
import Foundation
import Testing

@testable import BerryStore

@Suite("Fingerprint of where a connection leads")
struct ConnectionPlaceTests {
    private let shop = ConnectionProfile(
        driverID: "postgres", name: "Shop", host: "db.example", port: 5432, username: "app", database: "shop"
    )

    private var place: String { shop.placeFingerprint(database: "shop") }

    private func fingerprint(_ change: (inout ConnectionProfile) -> Void) -> String {
        var profile = shop
        change(&profile)
        return profile.placeFingerprint(database: profile.database)
    }

    @Test func eachPartOfThePlaceCounts() {
        let places = [
            place, fingerprint { $0.driverID = "mysql" }, fingerprint { $0.host = "other.example" },
            fingerprint { $0.port = 5433 }, fingerprint { $0.database = "blog" }, fingerprint { $0.filePath = "/data/shop.sqlite" },
            // The same letters in other parts.
            fingerprint { ($0.host, $0.database) = ("db.exampleshop", nil) },
        ]
        #expect(Set(places).count == places.count)
    }

    @Test func nameSignInAndSpellingDoNotCount() {
        #expect(fingerprint { $0.name = "Renamed" } == place)
        #expect(fingerprint { $0.username = "admin" } == place)
        #expect(fingerprint { $0.host = "DB.Example" } == place)
        #expect(fingerprint { $0.port = nil } == place)
        #expect(fingerprint { $0.database = "" } == fingerprint { $0.database = nil })
    }

    @Test(arguments: DriverID.allCases)
    func aNewNameOrLoginIsNoNewPlace(driver: DriverID) {
        for host in ["db.example", "localhost"] {
            let before = fingerprint { ($0.driverID, $0.host) = (driver.rawValue, host) }
            let after = fingerprint {
                ($0.driverID, $0.host) = (driver.rawValue, host)
                ($0.name, $0.username) = ("Renamed", "admin")
            }
            #expect(after == before)
        }
        func throughTunnel(as user: String, key: String?) -> String {
            fingerprint {
                ($0.driverID, $0.host, $0.username) = (driver.rawValue, "localhost", user)
                ($0.sshEnabled, $0.sshHost, $0.sshUsername, $0.sshKeyPath) = (true, "bastion.example", user, key)
            }
        }
        #expect(throughTunnel(as: "app", key: nil) == throughTunnel(as: "admin", key: "/keys/admin"))
    }

    /// The names of tables carry the database there.
    @Test func theDatabaseCountsWhereItIsNoSchema() {
        func place(_ driver: DriverID, _ database: String?) -> String {
            fingerprint { ($0.driverID, $0.database) = (driver.rawValue, database) }
        }
        #expect(place(.mysql, "shop") == place(.mysql, "blog"))
        #expect(place(.mysql, "shop") == place(.mysql, nil))
        for driver in [DriverID.postgres, .sqlserver] { #expect(place(driver, "shop") != place(driver, "blog")) }
    }

    private func tunnel(to host: String?, through sshHost: String?, port: Int? = nil, linkedTo alias: String? = nil) -> String {
        fingerprint {
            ($0.host, $0.sshEnabled, $0.sshHost, $0.sshPort, $0.sshConfigHost) = (host, true, sshHost, port, alias)
        }
    }

    @Test(arguments: ["localhost", "LOCALHOST", "127.0.0.1", "::1", "", nil])
    func aDatabaseOnTheSSHServerIsWhereThatServerIs(host: String?) {
        let place = tunnel(to: host, through: "one.example")
        #expect(place == tunnel(to: "localhost", through: "One.example", port: 22))
        #expect(place != tunnel(to: host, through: "two.example"))
        #expect(place != tunnel(to: host, through: "one.example", port: 2222))
        #expect(place != fingerprint { $0.host = host })
        // A host of the SSH config file.
        let linked = tunnel(to: host, through: nil, linkedTo: "one")
        #expect(linked != tunnel(to: host, through: nil, linkedTo: "two"))
    }

    @Test func anotherJumpServerIsNoNewPlace() {
        #expect(tunnel(to: "db.example", through: "one.example") == tunnel(to: "db.example", through: "two.example", port: 2222))
        #expect(tunnel(to: "db.example", through: "one.example") == place)
        // What is left of a tunnel that is switched off.
        #expect(fingerprint { ($0.host, $0.sshHost) = ("localhost", "one.example") } == fingerprint { $0.host = "localhost" })
    }

    /// The server takes the user's name for a database that is not named.
    @Test func aDatabaseThatIsNotNamedOnPostgreSQLIsTheUsers() {
        func unnamed(_ user: String?) -> String { fingerprint { ($0.database, $0.username) = (nil, user) } }
        #expect(unnamed("app") != unnamed("admin"))
        #expect(unnamed("app") == fingerprint { $0.database = "app" })
        #expect(unnamed(nil) == fingerprint { $0.database = "postgres" })
        #expect(shop.placeFingerprint(database: "blog") == fingerprint { $0.database = "blog" })
    }

    @Test func thisMacIsOnePlaceHoweverItIsWritten() {
        let local = fingerprint { $0.host = "localhost" }
        for host in ["LocalHost", "127.0.0.1", "::1", "[::1]", "", nil] { #expect(fingerprint { $0.host = host } == local) }
        #expect(local != place)
        // No host is the service of AWS there, not DynamoDB on this Mac.
        #expect(fingerprint { ($0.driverID, $0.host) = ("dynamodb", nil) } != fingerprint { ($0.driverID, $0.host) = ("dynamodb", "localhost") })
    }

    private func libSQL(_ host: String, port: Int? = nil, tlsMode: TLSMode = .require) -> String {
        ConnectionProfile(driverID: "libsql", name: "Shop", host: host, port: port, tlsMode: tlsMode.rawValue).placeFingerprint(database: nil)
    }

    @Test func aLibSQLDatabaseIsOnePlaceForEachScheme() {
        let place = libSQL("libsql://shop.example")
        for host in ["https://shop.example", "shop.example", "https://Shop.example:443/", "libsql://shop.example?authToken=abc"] {
            #expect(libSQL(host) == place)
            #expect(libSQL(host, port: 443) == place)
        }
        #expect(libSQL("shop.example/a", port: 8080, tlsMode: .disable) == libSQL("https://shop.example:8080/a/"))
        #expect(libSQL("http://shop.example") == libSQL("shop.example", tlsMode: .disable))
        for host in ["http://shop.example", "https://shop.example:8443", "https://shop.example/a", "https://blog.example"] {
            #expect(libSQL(host) != place)
        }
        // The driver reads an `@` behind the first slash as part of the path.
        #expect(libSQL("https://shop.example/a@blog.example") != libSQL("https://blog.example"))
    }

    /// A password can be changed, and nothing of it is kept.
    @Test func aPasswordInTheHostDoesNotCount() {
        for host in ["postgres://app:PASSWORD@db.example", "app:PASSWORD@db.example", "postgres://app:PASS/WORD@db.example", "db.example?password=PASSWORD"] {
            let first = fingerprint { $0.host = host }
            #expect(first == fingerprint { $0.host = host.replacingOccurrences(of: "WORD", with: "other") })
        }
        #expect(libSQL("https://app:first@shop.example?jwt=a") == libSQL("https://app:second@shop.example?jwt=b"))
    }

    /// The values are stored, so another one would say that every connection
    /// of that shape moved. They were computed apart from the code.
    @Test func theValuesStayTheSame() {
        #expect(place == "125b9c25d84ae4f4")
        #expect(fingerprint { $0.database = nil } == "2f7370efb7083001")
        #expect(fingerprint { ($0.username, $0.database) = (nil, nil) } == "a76ae05c044170d5")
        #expect(fingerprint { $0.host = "127.0.0.1" } == "8eaf3943d94d0ca5")
        #expect(fingerprint { $0.host = "app:secret@db.example" } == "125b9c25d84ae4f4")
        #expect(fingerprint { ($0.driverID, $0.port) = ("mysql", nil) } == "a8aa3377ead97017")
        #expect(fingerprint { ($0.driverID, $0.port, $0.database) = ("sqlserver", nil, nil) } == "18b34bc12de8ad0d")
        #expect(tunnel(to: "localhost", through: "one.example") == "12f6f1de4a163612")
        #expect(tunnel(to: "localhost", through: nil, linkedTo: "one") == "413e9c272446a166")
        #expect(tunnel(to: "db.example", through: "one.example") == "125b9c25d84ae4f4")
        let file = ConnectionProfile(driverID: "sqlite", name: "Shop", filePath: "/data/shop.sqlite")
        #expect(file.placeFingerprint(database: nil) == "96e96dfeb9d5cb35")
        #expect(libSQL("libsql://shop.example") == "7442f84d438ac519")
        #expect(libSQL("http://localhost:8080/a") == "e77d1068c684f8c7")
    }

    /// The usual port is part of the value where none is saved.
    @Test func theUsualPortsStayTheSame() {
        let ports: [DriverID: Int] = [
            .postgres: 5432, .mysql: 3306, .redis: 6379, .sqlserver: 1433, .mongodb: 27017, .qdrant: 6333, .elasticsearch: 9200,
            .dynamodb: 443, .libsql: 443, .sqlite: 0,
        ]
        #expect(ports.count == DriverID.allCases.count)
        for (driver, port) in ports {
            #expect(fingerprint { ($0.driverID, $0.port) = (driver.rawValue, nil) } == fingerprint { ($0.driverID, $0.port) = (driver.rawValue, port) })
        }
    }
}

@Suite("What is kept for a file that moved")
struct MovedPlaceTests {
    private let day = Date(timeIntervalSince1970: 1_797_000_000)
    private let file = ConnectionProfile(driverID: "sqlite", name: "Shop", filePath: "/data/old.sqlite")

    private func at(_ path: String, database: String? = nil) -> String {
        var profile = file
        profile.filePath = path
        return profile.placeFingerprint(database: database)
    }

    /// Keeps one of everything for `place`, with `rows` as the mark of it.
    private func keep(_ rows: Int64, for place: String, of id: UUID, in store: BerryStore) throws {
        let row = SchemaStatsRecord(
            profileID: id, database: nil, name: "logs", rows: rows, updatedAt: day, health: SchemaTableHealth()
        )
        try store.replaceSchemaStats(profileID: id, place: place, rows: [row], gaps: "[\(rows)]")
        try store.noteStatisticsFailure(profileID: id, place: place, at: day.addingTimeInterval(60), gaps: "[\(rows)]")
        try store.saveDailyReview(DailyReviewRecord(profileID: id, generatedAt: day, summaryJSON: "[\(rows)]", place: place))
        try store.saveMeasurements([
            MeasurementRecord(
                profileID: id, placeFingerprint: place, table: "logs", measure: "rows", isWhole: true, readAt: day, value: rows,
                evidenceJSON: "{}"
            ),
        ])
    }

    private func counted(_ store: BerryStore, at place: String) throws -> [Int64?] {
        try store.measurements(profileID: file.id, catalog: nil, placeFingerprint: place).map(\.value)
    }

    private func makeStore() throws -> BerryStore {
        let store = try BerryStore(path: ":memory:")
        try store.save(file)
        try store.updateSchemaGraphState(profileID: file.id) { $0.objectCount = 1 }
        return store
    }

    private func text(_ value: String, of name: String) -> SchemaAnnotationRecord {
        SchemaAnnotationRecord(
            profileID: file.id, name: name, kind: "table", field: "displayName", value: value, state: "confirmed", source: "person",
            changedAt: day
        )
    }

    private func days(_ store: BerryStore, at place: String) throws -> [Int64?] {
        try store.schemaStatsDays(profileID: file.id, place: place, database: nil, name: "logs").map(\.rows)
    }

    @Test func everythingGoesAlongWithTheFile() throws {
        let store = try makeStore(), old = at("/data/old.sqlite"), new = at("/data/new.sqlite")
        let listed = [SchemaListedObject(database: nil, name: "logs", kind: "table", fingerprint: "f")]
        _ = try store.applySchemaListing(
            profileID: file.id, objects: listed, relations: [], now: day, scope: PassScope(selectedSchemas: nil, place: old)
        )
        try keep(7, for: old, of: file.id, in: store)
        try store.updateSchemaGraphState(profileID: file.id) { ($0.routinesPlace, $0.routinesListedPlace) = (old, old) }
        // Each text has the place of its own database.
        for catalog in [nil, "archive"] {
            try store.changeSchemaAnnotations(profileID: file.id, catalog: catalog) { _ in
                (save: [text("Log", of: "logs")], delete: [], result: ())
            }
        }

        try store.updateConnection(id: file.id, key: nil, isSamePlace: true) { $0.filePath = "/data/new.sqlite" }

        #expect(try days(store, at: new) == [7] && days(store, at: old).isEmpty)
        #expect(try counted(store, at: new) == [7] && counted(store, at: old).isEmpty)
        #expect(try store.lastStatistics(profileID: file.id, place: new).rows.map(\.rows) == [7])
        #expect(try store.statisticsFailure(profileID: file.id, place: new)?.gaps == "[7]")
        #expect(try store.latestDailyReview(profileID: file.id, place: new)?.summaryJSON == "[7]")
        #expect(try store.schemaChangeMarks(profileID: file.id).map(\.place) == [new])
        let state = try store.schemaGraphState(profileID: file.id)
        #expect(state?.routinesPlace == new && state?.routinesListedPlace == new)
        for catalog in [nil, "archive"] {
            let places = try store.schemaAnnotations(profileID: file.id, catalog: catalog).map(\.place)
            #expect(places == [at("/data/new.sqlite", database: catalog)])
        }
    }

    @Test func whatTheNewPathHasAlreadyStays() throws {
        let store = try makeStore(), old = at("/data/old.sqlite"), new = at("/data/new.sqlite")
        try keep(5, for: new, of: file.id, in: store)
        try keep(7, for: old, of: file.id, in: store)

        try store.updateConnection(id: file.id, key: nil, isSamePlace: true) { $0.filePath = "/data/new.sqlite" }

        #expect(try days(store, at: new) == [5] && days(store, at: old) == [7])
        #expect(try counted(store, at: new) == [5] && counted(store, at: old) == [7])
        #expect(try store.statisticsFailure(profileID: file.id, place: new)?.gaps == "[5]")
    }

    /// A person who picks another file, and another connection to the same one.
    @Test func nothingElseMoves() throws {
        let store = try makeStore(), old = at("/data/old.sqlite")
        var other = ConnectionProfile(driverID: "sqlite", name: "Copy", filePath: "/data/old.sqlite")
        other.sortOrder = 1
        try store.save(other)
        try store.updateSchemaGraphState(profileID: other.id) { $0.objectCount = 1 }
        try keep(7, for: old, of: file.id, in: store)
        try keep(9, for: old, of: other.id, in: store)

        try store.updateConnection(id: file.id, key: nil) { $0.filePath = "/data/new.sqlite" }
        #expect(try days(store, at: old) == [7])

        try store.updateConnection(id: file.id, key: nil) { $0.filePath = "/data/old.sqlite" }
        try store.updateConnection(id: file.id, key: nil, isSamePlace: true) { $0.filePath = "/data/new.sqlite" }
        #expect(try store.schemaStatsDays(profileID: other.id, place: old, database: nil, name: "logs").map(\.rows) == [9])
        #expect(try store.lastStatistics(profileID: other.id, place: old).rows.map(\.rows) == [9])
    }
}
